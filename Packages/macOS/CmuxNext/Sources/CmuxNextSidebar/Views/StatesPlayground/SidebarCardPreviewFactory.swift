public import AppKit
public import CmuxNextDesign
import Foundation

/// Live native sidebar builders for the Sidebar Cards Playground (DEV and NIGHTLY).
/// Every card state renders inside a real `SidebarView` populated with representative sample
/// workspaces, groups, pinned rows, unread/working states, and footer spaces—never a standalone
/// mock card on a blank background.
@MainActor
public struct SidebarCardPreviewFactory {
    public init() {}
    /// Sample spaces so the real sidebar footer (space dots and search control) renders authentically.
    public static func sampleProfiles() -> [SidebarProfile] {
        [
            SidebarProfile(id: ProfileKey("sp-work"), name: "Work", color: .blue),
            SidebarProfile(id: ProfileKey("sp-personal"), name: "Personal", color: .purple),
            SidebarProfile(id: ProfileKey("sp-oss"), name: "OSS", color: .green),
        ]
    }

    /// Representative `SidebarModel` with Home, pinned rows, selected/working/unread/needs-you/error
    /// workspaces, an open group, a collapsed group with rolled-up activity, and a remote SSH section—
    /// ordered so every key state is immediately visible above the card slot while still scrollable.
    public static func sampleModel(expanded: Bool) -> SidebarModel {
        func row(_ id: String, _ title: String, machine: MachineID = .local, unread: UnreadState = .none,
                 activity: StatusIndicatorState = .idle, color: GroupColor? = nil,
                 message: String = "Pushed native Swift sidebar updates") -> SidebarWorkspace {
            var ws = SidebarWorkspace(id: WorkspaceID(id), machineID: machine, title: title,
                                      directory: "~/fun/cmux", branch: "feat-cmux-next",
                                      agentWorking: activity != .idle, color: color, kind: .terminal,
                                      unread: unread, activity: activity)
            ws.lastMessage = message
            return ws
        }
        let favicons = SidebarStatesPlaygroundFavicons()
        var docs = row("spc-docs", "github.com/manaflow-ai", message: "PR #77203 · Checks running")
        docs.kind = .browser
        docs.icon = favicons.mono.map { .favicon(SidebarFavicon($0)) } ?? .pagePlaceholder

        let homeID = LayoutItemID("spc_home")
        let pinA = LayoutItemID("spc_pin_a"), pinB = LayoutItemID("spc_pin_b")
        let pinWsA = WorkspaceID("spc-pin-ws-a"), pinWsB = WorkspaceID("spc-pin-ws-b")
        let top = LayoutSection(id: SidebarLayoutDocument.topSectionID, region: .top, look: .builtIn, arrangement: .list,
                                items: [LayoutItem(id: homeID, ref: SidebarLayoutDocument.homeRef)])
        let pinned = SidebarLayoutDocument.pinnedSection(items: [
            LayoutItem(id: pinA, ref: .workspace(pinWsA.rawValue)),
            LayoutItem(id: pinB, ref: .workspace(pinWsB.rawValue)),
        ])

        let local = SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: [
            .workspace(row("spc-selected", "cmux-next", color: .purple, message: "Moving sidebar surfaces to Swift")),
            .workspace(row("spc-working", "Agent working", activity: .working, message: "Running Azure Cobalt 200 build")),
            .workspace(row("spc-busy-unread", "Swift migration", unread: .dot, activity: .working, message: "3 files updated")),
            .workspace(row("spc-unread", "Unread reply", unread: .dot, message: "Ready for review")),
            .workspace(row("spc-needs-you", "Needs approval", activity: .waiting, message: "Confirm PR merge?")),
            .group(SidebarGroup(id: GroupID("spc-open"), name: "Core Architecture", color: .blue, workspaces: [
                row("spc-member-1", "Tab bar tools", message: "Flat mode native buttons"),
                docs,
            ])),
            .group(SidebarGroup(id: GroupID("spc-collapsed"), name: "Release & CI", color: .purple, isCollapsed: true, workspaces: [
                row("spc-roll-work", "Nightly build", activity: .working),
                row("spc-roll-wait", "Sign-off", activity: .waiting),
                row("spc-roll-unread", "Changelog", unread: .dot),
            ])),
            .workspace(row("spc-error", "Build failed", activity: .error, message: "Static check failure")),
            .workspace(row("spc-idle", "Scratchpad", message: "Idle terminal")),
        ])
        let remoteMachine = MachineID("spc-ssh")
        let remote = SidebarSection(kind: .machine(SidebarMachine(id: remoteMachine, name: "build-box", kind: .ssh)), nodes: [
            .workspace(row("spc-remote", "Cobalt runner", machine: remoteMachine, activity: .working, message: "Compiling CmuxNext")),
        ])

        let model = SidebarModel(sections: [
            SidebarSection(kind: .custom(SidebarCustomSection(id: top.id.rawValue)), nodes: []),
            SidebarSection(kind: .custom(SidebarCustomSection(id: pinned.id.rawValue)), nodes: []),
            local, remote,
        ], activeWorkspaceID: WorkspaceID("spc-selected"))
        model.layout = SidebarLayoutDocument(sections: [top, pinned])

        var homeInfo = SidebarItemInfo.fallback(for: top.items[0])
        homeInfo.unreadDot = true
        var pinInfoA = SidebarItemInfo(title: "Main Repo", symbol: "pin")
        pinInfoA.textOnly = true
        pinInfoA.workspace = pinWsA
        pinInfoA.workspaceRow = SidebarStatesPlaygroundFixture.pinnedRow
        var pinInfoB = SidebarItemInfo(title: "Design System", symbol: "pin")
        pinInfoB.textOnly = true
        pinInfoB.workspace = pinWsB
        pinInfoB.workspaceRow = SidebarStatesPlaygroundFixture.pinnedRow
        model.itemInfo = [homeID: homeInfo, pinA: pinInfoA, pinB: pinInfoB]

        let profiles = sampleProfiles()
        model.profiles = profiles
        model.activeProfileID = profiles.first?.id
        model.docDrag = SidebarDocDrag(item: { _ in nil }, section: { _ in nil }, begin: { _ in [:] }, drop: { _, _ in }, adoptRef: { _ in nil })
        model.expanded = expanded
        model.colorIndicator = .leftRail
        return model
    }

    /// Builds a real `SidebarView` populated with representative sample workspaces, groups,
    /// pinned rows, unread/working/needs-you/error states, and whichever card or chat history state
    /// is passed in. When `host` is provided, attaches the sidebar to `host` before laying out so
    /// every subview resolves the host's `ThemeScope`.
    public static func makeRealSidebar(
        in host: NSView? = nil,
        width: CGFloat = 268,
        height: CGFloat = 468,
        design: DesignSettings = .shared,
        expanded: Bool? = nil,
        updateCard: SidebarUpdateCard? = nil,
        updatedCard: SidebarUpdatedCard? = nil,
        noticeCard: SidebarNoticeCard? = nil,
        chatHistory: SidebarChatHistoryState? = nil,
        updateSurfaces: (any SidebarUpdateSurfaces)? = nil
    ) -> SidebarView {
        let isExpanded = expanded ?? (design.sidebarSections.density == .expanded)
        let model = sampleModel(expanded: isExpanded)
        model.updateCard = updateCard
        model.updatedCard = updatedCard
        model.noticeCard = noticeCard

        let sidebar = SidebarView(model: model, design: design)
        sidebar.titlebarHeightOverride = 28
        sidebar.headerHasWindowControls = false
        sidebar.titlebarLeadingReserve = 12
        sidebar.updatedCardView.anchor = .bottom
        sidebar.updateSurfaces = updateSurfaces
        sidebar.frame = NSRect(x: 0, y: 0, width: width, height: height)
        sidebar.list.onGroupEditorItem = { _, _ in }
        sidebar.list.chatHistory.bindOverride(chatHistory) { [weak sidebar] in
            sidebar?.list.reload(animated: false)
            sidebar?.layoutSubtreeIfNeeded()
        }
        host?.addSubview(sidebar)
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()
        sidebar.list.reload(animated: false)
        sidebar.layoutSubtreeIfNeeded()
        sidebar.list.fitToClip()
        sidebar.list.setWindowVisible(true)
        return sidebar
    }

    /// Wraps a real native popover view (`UpdatedNotesView`, `UpdateReadyHighlightsView`,
    /// `SidebarGroupEditorContentView`) in the production `Glass.makeMenuPanel` surface so anchored
    /// popover previews next to the real sidebar match the app's real glass treatment.
    public static func popoverPanel(_ content: NSView, width: CGFloat, height: CGFloat, in host: NSView? = nil) -> NSView {
        content.frame = NSRect(x: 0, y: 0, width: width, height: height)
        content.autoresizingMask = [.width, .height]
        let panel = Glass.makeMenuPanel(content: content)
        panel.translatesAutoresizingMaskIntoConstraints = true
        panel.frame = NSRect(x: 0, y: 0, width: width, height: height)
        host?.addSubview(panel)
        panel.layoutSubtreeIfNeeded()
        content.frame = panel.contentView.bounds
        return panel
    }

    /// Real native Workspace Group Editor (`SidebarGroupEditorContentView`) inside the production
    /// glass menu panel, sized to `width`.
    public static func groupEditor(group: SidebarGroup, items: [[SidebarGroupEditorItem]], width: CGFloat, in host: NSView? = nil) -> NSView {
        let content = SidebarGroupEditorContentView(frame: NSRect(x: 0, y: 0, width: width, height: 220))
        content.configure(group: group, items: items, draft: nil, palette: DesignSettings.shared.sidebarSections.groupPalette)
        let h = content.fittingHeight(forWidth: width)
        return popoverPanel(content, width: width, height: h, in: host)
    }
}
