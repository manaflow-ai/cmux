import Foundation

/// One mirrored tmux pane that find-window can search, with the names it is known by.
struct RemoteTmuxFindWindowCandidate: Identifiable, Equatable, Sendable {
    /// A pane id is unique only within its tmux server.
    struct ID: Hashable, Sendable {
        let hostKey: String
        let paneId: Int
    }

    let id: ID
    /// The host as shown in the sidebar, for telling hosts apart.
    let hostLabel: String
    let sessionName: String
    let windowId: Int
    /// `#{window_name}`, the mirrored tab's title.
    let windowName: String
    /// The pane's position in its window, from 0.
    let paneIndex: Int
    /// Panes in the window; a window with one pane needs no pane label.
    let windowPaneCount: Int
    /// "pane 2" for a window with several panes, nil for a window with one. Built once
    /// here rather than each time a result row draws.
    let paneLabel: String?
    /// `#{pane_title}` as tmux has it, host-name default included.
    let paneTitle: String
    /// The pane title unless it is only the host-name default tmux fills in.
    let intentionalPaneTitle: String?
    let workspaceId: UUID
    /// The cmux surface rendering the pane, once it is mounted.
    let surfaceId: UUID?
    /// Tab order across every searched pane, for stable result order.
    let order: Int
    /// Whether the pane is in the workspace that was focused when find-window opened,
    /// whose panes are read first.
    let isInFocusedWorkspace: Bool

    /// The tmux pane id, read from ``id`` so the two can't disagree.
    var paneId: Int { id.paneId }

    init(
        id: ID,
        hostLabel: String,
        sessionName: String,
        windowId: Int,
        windowName: String,
        paneIndex: Int,
        windowPaneCount: Int,
        paneTitle: String,
        intentionalPaneTitle: String?,
        workspaceId: UUID,
        surfaceId: UUID?,
        order: Int,
        isInFocusedWorkspace: Bool = false
    ) {
        self.id = id
        self.hostLabel = hostLabel
        self.sessionName = sessionName
        self.windowId = windowId
        self.windowName = windowName
        self.paneIndex = paneIndex
        self.windowPaneCount = windowPaneCount
        self.paneLabel = windowPaneCount > 1
            ? String(
                format: String(localized: "remoteTmux.findWindow.paneLabel", defaultValue: "pane %@"),
                String(paneIndex + 1)
            )
            : nil
        self.paneTitle = paneTitle
        self.intentionalPaneTitle = intentionalPaneTitle
        self.workspaceId = workspaceId
        self.surfaceId = surfaceId
        self.order = order
        self.isInFocusedWorkspace = isInFocusedWorkspace
    }
}
