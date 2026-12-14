import AppKit
import CmuxNextBridge
@testable import CmuxNextDaemon
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// Austin (2026-12-04): Cmd-Shift-] / [ selected a workspace below the visible part of the sidebar and the sidebar did
/// not scroll to it. The reveal measured the whole clip, but the Needs You tray draws over the list's bottom (the
/// scroll view's bottom content inset) and the traffic lights mask the clip's top while it is scrolled
/// (`stickyTopInset`): a selected row under either was "in view" and nothing scrolled. Every selection change, by any
/// path (keys, palette, CLI, a notification), reveals through `selectionReveal`, so each step here must land the row
/// clear of both.
@MainActor @Suite(.serialized, .closesItsWindows)
struct SidebarSelectionClearOfCoversTests {
    private static let tray: CGFloat = 120
    private static let mask: CGFloat = 40

    /// The local machine's section with 40 workspaces, in a 240 x 420 window, the first selected.
    private static func makeSidebar() throws -> (SidebarModel, SidebarView, NSWindow, [WorkspaceID]) {
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: (1...40).map {
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64($0)), key: nil, resourceID: ResourceID(rawValue: "ws-\($0)"), name: "w\($0)")
        }))
        let sections = SidebarMapping.shared.sections(store.sidebarSections, machine: SidebarMachine(id: .local, name: "This Mac", kind: .local))
        let ids = try #require(sections.first?.workspaces.map(\.id))
        let model = SidebarModel(sections: sections, activeWorkspaceID: ids[0])
        let sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.frame = NSRect(x: 0, y: 0, width: 240, height: 420)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 240, height: 420), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(sidebar)
        sidebar.layoutSubtreeIfNeeded()
        sidebar.list.reload(animated: false)
        return (model, sidebar, window, ids)
    }

    /// The covers as the sidebar's layout sets them: the tray's room (`layoutNeedsYou`) and the lights' mask
    /// (`clipBandsUnderTrafficLights`). Set before each step: a layout pass of this test window puts back its own.
    private static func cover(_ sidebar: SidebarView) {
        sidebar.scrollView.contentInsets.bottom = tray
        sidebar.list.stickyTopInset = mask
    }

    /// Whether `id`'s row shows whole between the mask (only while the list is scrolled) and the tray.
    private static func showsClear(_ list: SidebarListView, _ id: WorkspaceID) throws -> Bool {
        let clip = try #require(list.enclosingScrollView?.contentView)
        let row = try #require(list.displayed.row(for: .workspace(id)))
        let top = clip.bounds.minY + (clip.bounds.minY > 0.5 ? mask : 0)
        return row.y >= top - 0.5 && row.y + row.height <= clip.bounds.maxY - tray + 0.5
    }

    private static func step(_ model: SidebarModel, _ sidebar: SidebarView, to id: WorkspaceID) {
        cover(sidebar)
        model.apply(.select(id))
        sidebar.renderNow()
    }

    @Test func steppingDownNeverLeavesTheSelectionUnderTheNeedsYouTray() throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let (model, sidebar, window, ids) = try Self.makeSidebar()
        defer { window.close() }
        try #require(sidebar.list.enclosingScrollView?.contentView.bounds.height ?? 0 > Self.tray + Self.mask)
        for id in ids.dropFirst() {
            Self.step(model, sidebar, to: id)
            #expect(try Self.showsClear(sidebar.list, id), "Cmd-Shift-] selected \(id.rawValue) under the Needs You tray")
        }
    }

    @Test func steppingUpNeverLeavesTheSelectionUnderTheTrafficLights() throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let (model, sidebar, window, ids) = try Self.makeSidebar()
        defer { window.close() }
        Self.step(model, sidebar, to: try #require(ids.last))
        try #require(sidebar.list.enclosingScrollView?.contentView.bounds.minY ?? 0 > Self.mask, "the list did not scroll to its end")
        for id in ids.reversed().dropFirst() {
            Self.step(model, sidebar, to: id)
            #expect(try Self.showsClear(sidebar.list, id), "Cmd-Shift-[ selected \(id.rawValue) under the traffic lights' mask")
        }
    }

    /// The CLI's `cmux workspace focus` far from the shown rows: a jump, not a step.
    @Test func aFarSelectionComesClearOfBothCovers() throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let (model, sidebar, window, ids) = try Self.makeSidebar()
        defer { window.close() }
        for id in [ids[39], ids[0], ids[25], ids[10], ids[38]] {
            Self.step(model, sidebar, to: id)
            #expect(try Self.showsClear(sidebar.list, id), "selecting \(id.rawValue) left it under a cover")
        }
    }
}
