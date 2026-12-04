import AppKit
import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextSidebar

// The UI shell's real-sidebar scenes (`--scene sidebar`, `--scene updated-card`): the app's own SidebarView over a
// fixed model (Home and a pinned workspace in the top bands, This Mac's rows and a group), in a window of the
// sidebar's width. Built from CmuxNextSidebar's public model only, here in the shell, so no app module changes and
// Release builds carry none of it.

@MainActor
final class UiShellSidebarWindow {
    private var window: NSWindow?

    /// Opens the sidebar, its rows two lines tall when `expanded`, with the "Updated" card when `updatedCard`.
    func show(expanded: Bool = false, updatedCard: Bool = false) {
        let model = Self.model(expanded: expanded)
        if updatedCard {
            // Screenshot only (CMUX-1240, never landed): the memory card as AppServices.memoryAsk builds it.
            var card = SidebarNoticeCard(id: "memory-pressure.shot", symbol: "memorychip", title: "Memory is running low",
                                         detail: "Programs you\u{2019}re running in cmux are using 2.4 GB. cmux itself is using 1.1 GB.",
                                         lines: ["perl in api-server (1.5 GB)", "python3 in ios-app (802 MB)"],
                                         actions: [SidebarNoticeCard.Action(id: "stop", title: "Quit perl", prominent: true),
                                                   SidebarNoticeCard.Action(id: "show", title: "Show")],
                                         dismissLabel: "Dismiss")
            card.awaitsAnswer = true
            model.noticeCard = card
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 720),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = updatedCard ? "Sidebar: Updated card" : "Sidebar"
        window.isReleasedWhenClosed = false
        let root = UiShellWindowBackground(frame: NSRect(x: 0, y: 0, width: 280, height: 720))
        let sidebar = SidebarView(model: model, design: .shared)
        sidebar.frame = root.bounds
        sidebar.autoresizingMask = [.width, .height]
        root.addSubview(sidebar)
        window.contentView = root
        window.center()
        window.makeKeyAndOrderFront(nil)
        sidebar.layoutSubtreeIfNeeded()
        self.window = window
    }

    static let home = LayoutItemID("ui_home"), pin = LayoutItemID("ui_pin")
    static let pinned = WorkspaceID("ui-pinned"), selected = WorkspaceID("ui-selected")

    /// Home, a pin, a selected colored row, the working, unread, needs-you and failed rows, a group and a collapsed one.
    static func model(expanded: Bool) -> SidebarModel {
        func row(_ id: String, _ title: String, unread: UnreadState = .none, activity: StatusIndicatorState = .idle,
                 color: GroupColor? = nil) -> SidebarWorkspace {
            var row = SidebarWorkspace(id: WorkspaceID(id), machineID: .local, title: title, directory: "~/fun/cmux",
                                       branch: "feat-cmux-next", agentWorking: activity != .idle, color: color,
                                       kind: .terminal, unread: unread, activity: activity)
            row.lastMessage = "Pushed the fix and the gallery"
            return row
        }
        let top = LayoutSection(id: SidebarLayoutDocument.topSectionID, region: .top, look: .builtIn, arrangement: .list,
                                items: [LayoutItem(id: home, ref: SidebarLayoutDocument.homeRef)])
        let pins = SidebarLayoutDocument.pinnedSection(items: [LayoutItem(id: pin, ref: .workspace(pinned.rawValue))])
        let local = SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: [
            .workspace(row(selected.rawValue, "Selected workspace", color: .purple)),
            .workspace(row("ui-idle", "api-server")),
            .workspace(row("ui-busy", "ios-app", activity: .working)),
            .workspace(row("ui-unread", "Unread reply", unread: .dot)),
            .workspace(row("ui-needs-you", "Agent needs you", activity: .waiting)),
            .workspace(row("ui-error", "Build failed", activity: .error)),
            .group(SidebarGroup(id: GroupID("ui-open"), name: "Open group", color: .blue,
                                workspaces: [row("ui-member", "Group member")])),
            .group(SidebarGroup(id: GroupID("ui-collapsed"), name: "Collapsed group", color: .purple, isCollapsed: true,
                                workspaces: [row("ui-rollup", "Rolled-up working", activity: .working)])),
        ])
        let model = SidebarModel(sections: [
            SidebarSection(kind: .custom(SidebarCustomSection(id: top.id.rawValue)), nodes: []),
            SidebarSection(kind: .custom(SidebarCustomSection(id: pins.id.rawValue)), nodes: []),
            local,
        ], activeWorkspaceID: selected)
        model.layout = SidebarLayoutDocument(sections: [top, pins])
        var homeInfo = SidebarItemInfo.fallback(for: top.items[0])
        homeInfo.unreadDot = true
        var pinInfo = SidebarItemInfo(title: "Pinned workspace", symbol: "textformat")
        pinInfo.textOnly = true
        pinInfo.workspace = pinned
        pinInfo.workspaceRow = SidebarWorkspace(id: pinned, machineID: .local, title: "Pinned workspace",
                                                directory: "~/fun/cmux", branch: "feat-cmux-next", kind: .terminal)
        model.itemInfo = [home: homeInfo, pin: pinInfo]
        model.docDrag = SidebarDocDrag(item: { _ in nil }, section: { _ in nil }, begin: { _ in [:] }, drop: { _, _ in },
                                       adoptRef: { _ in nil })
        model.expanded = expanded
        return model
    }
}

/// The window behind the sidebar: the theme's window background, resolved in the view's own appearance at draw.
final class UiShellWindowBackground: NSView {
    override func draw(_ dirtyRect: NSRect) {
        Palette.windowBackground.withAlphaComponent(1).setFill()
        dirtyRect.fill()
    }
}
