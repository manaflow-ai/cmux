import Foundation

extension WorkspaceHoverCardContent {
    /// The fact kind of the "Since you looked" line.
    static let sinceLookedKind = "sinceLooked"

    /// What the workspace's agents did after `looked` (`SidebarLookedStore`), from its history:
    /// "Since you looked: Done: 3 · Asked: 1 · Failed: 1". Nil when nothing happened since.
    static func sinceLooked(_ timeline: [SidebarTimelineEntry], after looked: Date) -> String? {
        guard let since = RustSidebarHoverCard.sinceLooked(timeline, after: looked.timeIntervalSince1970) else { return nil }
        let parts = [(since.done, Strings.sinceLookedDone), (since.asked, Strings.sinceLookedAsked), (since.failed, Strings.sinceLookedFailed)]
            .compactMap { count, word in count > 0 ? word(count) : nil }
        return Strings.sinceLooked(parts.joined(separator: WorkspaceRowContent.separator))
    }
}
