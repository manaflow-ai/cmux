public import Foundation

/// Refusals and menu titles of the workspace verbs (Resources/WorkspaceVerbs.xcstrings).
public nonisolated struct WorkspaceVerbStrings {
    public nonisolated init() {}
    /// The local machine in a machine list.
    public static var thisMac: String { text("workspaceVerbs.thisMac", "This Mac") }
    public static var noDirectory: String { text("workspaceVerbs.refusal.noDirectory", "the workspace has no terminal with a known directory") }
    public static var noMachine: String { text("workspaceVerbs.refusal.noMachine", "a machine argument naming a connected machine is required") }
    public static var machineNotConnected: String { text("workspaceVerbs.refusal.machineNotConnected", "the machine is not connected") }
    /// A Cloud chat's machine terminal or machine browser whose chat is closed: a new terminal or browser from it opens nothing.
    public static var cloudChatClosed: String { text("workspaceVerbs.refusal.cloudChatClosed", "this tab's Cloud chat is closed; open the chat to use its machine") }
    public static var noLastUsed: String { text("workspaceVerbs.refusal.noLastUsed", "this window has not shown another workspace yet") }
    public static var invalidIcon: String { text("workspaceVerbs.refusal.invalidIcon", "the icon must be an SF Symbol name or one emoji") }
    public static var mergeTargetRequired: String { text("workspaceVerbs.refusal.mergeTargetRequired", "an into argument naming a workspace is required") }
    public static var mergeIntoItself: String { text("workspaceVerbs.refusal.mergeIntoItself", "a workspace cannot merge into itself") }
    public static var mergeIntoHome: String { text("workspaceVerbs.refusal.mergeIntoHome", "a workspace cannot merge into Home") }
    public static var otherMachine: String { text("workspaceVerbs.refusal.otherMachine", "tabs cannot move to a workspace on another machine") }
    public static var anchorElsewhere: String { text("workspaceVerbs.refusal.anchorElsewhere", "the anchor must be another workspace in the same sidebar section") }
    public static var onlyPane: String { text("workspaceVerbs.refusal.onlyPane", "the pane is the only pane of its workspace") }
    public static var paneAlreadyInWorkspace: String { text("workspaceVerbs.refusal.paneAlreadyInWorkspace", "the pane is already in that workspace") }
    /// A grouped row's Move to Top and Move to Bottom (they move it inside its group).
    public static var moveToTopOfGroup: String { text("workspaceVerbs.moveToTopOfGroup", "Move to Top of Group") }
    public static var moveToBottomOfGroup: String { text("workspaceVerbs.moveToBottomOfGroup", "Move to Bottom of Group") }
    /// A group header's Pin row, titled as the change it makes (pinned groups list first).
    public static var pinGroup: String { text("workspaceVerbs.pinGroup", "Pin Group") }
    public static var unpinGroup: String { text("workspaceVerbs.unpinGroup", "Unpin Group") }
    /// A group header's Collapse/Expand row, titled as the change it makes.
    public static var collapseGroup: String { text("workspaceVerbs.collapseGroup", "Collapse Group") }
    public static var subgroupTooDeep: String { text("workspaceVerbs.refusal.subgroupTooDeep", "groups nest at most 16 levels deep") }
    public static var subgroupNeedsDocument: String { text("workspaceVerbs.refusal.subgroupNeedsDocument", "this sidebar cannot nest groups yet") }
    public static var expandGroup: String { text("workspaceVerbs.expandGroup", "Expand Group") }

    private static func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, table: "WorkspaceVerbs", bundle: .localizedModule)
    }
}
