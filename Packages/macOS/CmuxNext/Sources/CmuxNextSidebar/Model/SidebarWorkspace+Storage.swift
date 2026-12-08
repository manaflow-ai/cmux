import CmuxNextDesign
import CmuxNextIcons
import Foundation

/// The storage of a workspace row (``SidebarWorkspace``): its fields, and the box copies of one row share.
nonisolated extension SidebarWorkspace {
    /// The stored fields (the documentation of each is on the row's property of the same name).
    struct Fields: Hashable, Sendable {
        var id: WorkspaceID
        var machineID: MachineID
        var title: String
        var directory: String?
        var branch: String?
        var process: String?
        var status: String?
        var ports: String?
        var pullRequest: String?
        var lastActivity: Date?
        var rowKind: WorkspaceRowKind
        var agentWorking: Bool
        var agentDone: Bool = false
        var agentChip: SidebarPriorityEntry.State?
        var agentStep: String?
        var chatStatus: String?
        var icon: WorkspaceIcon?
        var iconFromShownTab: Bool = false
        var color: GroupColor?
        var kind: SidebarWorkspaceKind
        var kindBrand: String?
        var unread: UnreadState
        var activity: StatusIndicatorState
        var activityStyle: StatusIndicatorStyle?
        var activityGlyph: SidebarRowGlyph?
        var activityFromProgram: Bool = false
        var agentBrand: String?
        var agentIcon: SidebarAgentIcon?
        var chiefAvatar: SidebarChiefAvatar?
        var agentName: String?
        var agentSessionID: String?
        var agentDisplayName: String?
        var agentFormerName: String?
        var lastMessage: String?
        var chatActivity: Date?
        var notificationText: String?
        var progress: SidebarProgress?
        var tabs: [SidebarTab]
        var focusedTab: TabID?
        var rowState: SidebarRowState
        var muted: Bool
        var isClosable: Bool
        var folder: String?
        var stage: String?
        var isArchived: Bool = false
        var isPinnedInGroup: Bool = false
        var presence: [SidebarPresence] = []
        var reported: SidebarWorkspaceStatus?
        var audio: SidebarWorkspaceAudio?
        var checklist: [SidebarChecklistItem] = []
        var detail: SidebarWorkspaceDetail = SidebarWorkspaceDetail()
        var subagents: SidebarSubagents?
        var workspaceDescription: String?
        var taskStatus: SidebarTaskStatus?
        var titleWeight: SidebarRowDecoration.Weight?
        var paneShape: SidebarPaneShape?

        init(
            id: WorkspaceID,
            machineID: MachineID = .local,
            title: String,
            directory: String? = nil,
            branch: String? = nil,
            process: String? = nil,
            status: String? = nil,
            ports: String? = nil,
            pullRequest: String? = nil,
            lastActivity: Date? = nil,
            rowKind: WorkspaceRowKind? = nil,
            agentWorking: Bool = false,
            icon: WorkspaceIcon? = nil,
            color: GroupColor? = nil,
            kind: SidebarWorkspaceKind = .terminal,
            kindBrand: String? = nil,
            unread: UnreadState = .none,
            activity: StatusIndicatorState = .idle,
            activityStyle: StatusIndicatorStyle? = nil,
            agentBrand: String? = nil,
            agentIcon: SidebarAgentIcon? = nil,
            agentName: String? = nil,
            progress: SidebarProgress? = nil,
            tabs: [SidebarTab] = [],
            rowState: SidebarRowState = .live,
            muted: Bool = false,
            isClosable: Bool = true,
            folder: String? = nil,
            stage: String? = nil
        ) {
            self.id = id
            self.machineID = machineID
            self.title = title
            self.directory = directory
            self.branch = branch
            self.process = process
            self.status = status
            self.ports = ports
            self.pullRequest = pullRequest
            self.lastActivity = lastActivity
            self.rowKind = rowKind ?? kind.rowKind
            self.agentWorking = agentWorking
            self.icon = icon
            self.color = color
            self.kind = kind
            self.kindBrand = kindBrand
            self.unread = unread
            self.activity = activity
            self.activityStyle = activityStyle
            self.agentBrand = agentBrand
            self.agentIcon = agentIcon
            self.agentName = agentName
            self.progress = progress
            self.tabs = tabs
            self.rowState = rowState
            self.muted = muted
            self.isClosable = isClosable
            self.folder = folder
            self.stage = stage
        }
    }

    /// The shared storage of one row's fields.
    /// Copy-on-write, as Array's buffer: `fields` is written only through `SidebarWorkspace.unique()`, after
    /// `isKnownUniquelyReferenced` shows that no other copy holds this box. A box two copies share is never written.
    // crash-allow: written only while uniquely held (isKnownUniquelyReferenced, copy-on-write); a shared box is never written
    final class Box: @unchecked Sendable {
        var fields: Fields
        init(_ fields: Fields) { self.fields = fields }
    }
}
