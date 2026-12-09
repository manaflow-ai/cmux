import Foundation

/// Archive titles and refusals (Resources/SidebarArchive.xcstrings): the menu rows read as the change
/// they make, and each is the undo step's name.
nonisolated enum ArchiveStrings {
    static var archiveWorkspace: String { text("archive.archiveWorkspace", "Archive Workspace") }
    static var unarchiveWorkspace: String { text("archive.unarchiveWorkspace", "Unarchive Workspace") }
    static var archiveWorkspaces: String { text("archive.archiveWorkspaces", "Archive Workspaces") }
    static var unarchiveWorkspaces: String { text("archive.unarchiveWorkspaces", "Unarchive Workspaces") }
    static var archiveGroup: String { text("archive.archiveGroup", "Archive Group") }
    static var unarchiveGroup: String { text("archive.unarchiveGroup", "Unarchive Group") }
    static var archiveItem: String { text("archive.archiveItem", "Archive Item") }
    static var unarchiveItem: String { text("archive.unarchiveItem", "Unarchive Item") }
    static var needsDocument: String { text("archive.refusal.needsDocument", "this sidebar cannot archive items yet") }
    static var notPlacedYet: String { text("archive.refusal.notPlacedYet", "the workspace is still being added to the sidebar") }
    static var autoArchiveRuleTitle: String { text("autoArchive.ruleTitle", "Set Group Auto-Archive") }
    static var autoArchiveBadRule: String { text("autoArchive.refusal.badRule", "auto-archive takes default, never or a number of hours") }
    static var autoArchiveNeedsItem: String { text("autoArchive.refusal.needsItem", "name an archived workspace item, or all") }
    static var noSuchItem: String { text("archive.refusal.noSuchItem", "no such sidebar item") }
    static var groupSortNeedsDocument: String { text("groupSort.refusal.needsDocument", "this sidebar cannot sort groups yet") }
    static var groupSortBadValue: String { text("groupSort.refusal.badSort", "a group sorts by manual, name or recent") }

    static var noOtherWorkspaces: String {
        text("archive.refusal.noOtherWorkspaces", "There are no other workspaces to archive. Pinned workspaces stay.")
    }
    static var noOtherWorkspacesInGroup: String {
        text("archive.refusal.noOtherWorkspacesInGroup", "There are no other workspaces in this group to archive. Pinned workspaces stay.")
    }
    static var noWorkspacesBelow: String { text("archive.refusal.noWorkspacesBelow", "There are no workspaces below to archive. Pinned workspaces stay.") }
    static var noWorkspacesAbove: String { text("archive.refusal.noWorkspacesAbove", "There are no workspaces above to archive. Pinned workspaces stay.") }

    private static func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, table: "SidebarArchive", bundle: .localizedModule)
    }
}
