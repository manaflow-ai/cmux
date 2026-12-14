import CmuxNextDesign
import Foundation

nonisolated extension WorkspaceRowContent {
    /// A title template keeps the native breadcrumb/subagent name and the
    /// configured facts in the reducer's order, without inventing another title.
    public enum TitlePart: Hashable, Sendable {
        case name
        case text(String)
    }

    public func displayedTitle(_ name: String) -> String {
        guard let titleParts else { return name }
        return titleParts.map { part in
            switch part { case .name: name; case let .text(text): text }
        }.joined(separator: Self.separator)
    }

    /// A layout's row (`sidebar_row_content::row::layout`): token validity and placement were decided by
    /// Rust at settings reload; this call formats the row's facts in the layout's order.
    init(_ ws: SidebarWorkspace, layout: WorkspaceRowLayout, now: Date) {
        let reads = layout.lines.contains { $0.contains(WorkspaceRowElement.lastActivity.rawValue) }
        let last = reads ? ws.rowAge.map { Self.activityText($0, now: now) } : nil
        let request = LayoutWire(facts: RowFactsWire(ws, lastActivity: last, chatStatus: true), lines: layout.lines, icon: layout.slots.icon,
                                 working: layout.slots.working, progress: layout.slots.progress,
                                 entry_limit: SidebarWorkspaceStatus.visibleEntryLimit)
        let reply = RowContentFFI.call(request, as: LayoutWire.Reply.self)
        self.init(icon: reply?.icon == true ? ws.icon : nil, activity: reply?.activity.value ?? .idle,
                  progress: reply?.progress == true ? ws.progress : nil, showsWorking: reply?.shows_working ?? false)
        titleParts = reply?.title_parts.map { $0.text.map(TitlePart.text) ?? .name } ?? [.name]
        detail = reply?.detail
        meta = reply?.meta
    }

    private struct LayoutWire: Encodable {
        struct Part: Decodable { var text: String? }
        struct Reply: Decodable {
            var icon: Bool, activity: RowStateWire, progress, shows_working: Bool, title_parts: [Part], detail, meta: String?
        }
        let op = "layout"
        var facts: RowFactsWire, lines: [[String]], icon, working, progress: Bool, entry_limit: Int
    }
}
