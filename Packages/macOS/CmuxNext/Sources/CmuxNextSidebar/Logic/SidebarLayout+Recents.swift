import CoreGraphics
import Foundation

// Projects and Recents (`sidebar.groupBy` = recents, off by default). Lawrence 2026-11-05: "similar thing in sidebar as
// chatgpt app, make it an option, basically u have projects/groups at the top, and show more, and you have recents as
// well". Every computer's groups list first under one "Projects" header: the first `projectLimit` top-level groups, then a
// "Show N more" row for the rest. Then every workspace in no group lists under one "Recents" header, the newest activity
// first. Pinned and the document's sections lay out as before. A filter and the session tree list every row in place, as
// before; Group by Status wins over it (`SidebarGrouping.groupsByRecents`). The list does not reorder by drag while it
// is on (`SidebarGrouping.isGrouped`).
nonisolated extension SidebarLayout {
    /// How many top-level groups Projects lists before its "Show N more" row (ChatGPT's sidebar shows five).
    static let projectLimit = 5

    /// Whether this layout draws Projects and Recents: on, and no filter or session tree.
    static func drawsRecents(_ o: SidebarLayoutOptions) -> Bool {
        o.grouping.groupsByRecents && o.filterMatches == nil && o.sessionTree == nil
    }
}
