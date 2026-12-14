#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// Chief's own panes and tabs, as the Mac shows them: its Home workspace (daemon `kind: "home"`)
/// less the pinned chat dock column that holds the Chief conversation. On the Mac, everything
/// Chief opens (a terminal, a browser page, a split) lands to the right of that dock, so this is
/// "Chief's panes" there (plans/cmux-next/home-chief-pane.md). The phone's Chief tab already
/// shows the conversation; this is the rest.
///
/// The phone reads it from the same `list-workspaces` reply as every other workspace (the
/// Mac's Homes are parsed into `DaemonTree.homeWorkspaces` and kept out of the Workspaces
/// list). No new message: the store keeps one area per Mac (``AppStore/chiefHomes``).
public enum ChiefArea {
    /// `home` less the panes in `chatDock` (the Mac's `agent_chat` dock panes, `DaemonTree.chatDockPanes`)
    /// and their tabs, and less every other docked column's panes when the Mac named no dock
    /// (an older daemon). The result keeps the Home's id and Mac, so a tab's actions reach it.
    public static func strip(_ home: Workspace, chatDock: Set<Int>) -> Workspace {
        guard let layout = home.layout else { return home }
        var dock = chatDock
        if dock.isEmpty {
            for screen in layout.screens {
                for column in screen.columns where column.dock != nil {
                    dock.formUnion(column.rows.isEmpty ? column.root?.paneIDs ?? [] : column.rows.flatMap(\.root.paneIDs))
                }
            }
        }
        let screens = layout.screens.map { screen in
            let panes = screen.panes.filter { !dock.contains($0.id) }
            return WorkspaceLayout.Screen(
                id: screen.id, name: screen.name, isActive: screen.isActive, panes: panes,
                root: screen.root?.removing(dock),
                columns: screen.columns.compactMap { column in
                    guard column.dock == nil || !(column.root?.paneIDs ?? []).allSatisfy(dock.contains) else { return nil }
                    var column = column
                    column.root = column.root?.removing(dock)
                    return column
                },
                equalizable: screen.equalizable.compactMap { $0.removing(dock) })
        }
        let kept = Set(screens.flatMap { $0.panes.flatMap(\.tabIDs) })
        var area = home
        // The Mac names its Home "Home" inside; the person knows it as Chief's (the sidebar's "Chief").
        area.title = "Chief"
        area.tabs = home.tabs.filter { kept.contains($0.id) }
        area.layout = WorkspaceLayout(screens: screens)
        return area
    }

    /// One pane of Chief's area and its tabs, in the Mac's order.
    public struct PaneTabs: Identifiable, Hashable, Sendable {
        public var pane: WorkspaceLayout.Pane
        public var tabs: [WorkspaceTab]
        /// "Pane 2", or the name the person gave it on the Mac.
        public var title: String
        public var id: Int { pane.id }
    }

    /// The area's panes on its shown screen, each with its tabs (empty panes left out).
    public static func panes(_ area: Workspace) -> [PaneTabs] {
        guard let screen = area.layout?.activeScreen else {
            // No tree from the Mac (mock data): one pane of every tab.
            return area.tabs.isEmpty ? [] : [PaneTabs(pane: .init(id: 0, tabIDs: area.tabs.map(\.id)), tabs: area.tabs, title: "Pane 1")]
        }
        let byID = Dictionary(area.tabs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return screen.panes.enumerated().compactMap { index, pane in
            let tabs = pane.tabIDs.compactMap { byID[$0] }
            guard !tabs.isEmpty else { return nil }
            return PaneTabs(pane: pane, tabs: tabs, title: pane.name.isEmpty ? "Pane \(index + 1)" : pane.name)
        }
    }

    #if canImport(CoreGraphics)
    /// Each pane's frame in a `size` box, from the shown screen's split tree (columns side by side
    /// at their widths). Nil when the Mac sent no tree.
    public static func frames(_ area: Workspace, in size: CGSize) -> [Int: CGRect]? {
        guard let screen = area.layout?.activeScreen else { return nil }
        let rect = CGRect(origin: .zero, size: size)
        let columns = screen.columns.filter { $0.root != nil || !$0.rows.isEmpty }
        if columns.isEmpty { return screen.root?.frames(in: rect) }
        let total = columns.reduce(0) { $0 + max($1.width, 0) }
        guard total > 0 else { return screen.root?.frames(in: rect) }
        var frames: [Int: CGRect] = [:]
        var x: CGFloat = 0
        for column in columns {
            let width = size.width * CGFloat(max(column.width, 0) / total)
            frames.merge(column.frames(in: CGRect(x: x, y: 0, width: width, height: size.height))) { lhs, _ in lhs }
            x += width
        }
        return frames
    }
    #endif
}

extension AppStore {
    /// Chief's area on `macID` (``ChiefArea``), nil before that Mac listed its Home. With no Mac
    /// named, the area of the first Mac by id (mock data, one Mac).
    public func chiefArea(macID: String?) -> Workspace? {
        guard let macID else { return chiefHomes.values.min { $0.macID < $1.macID } }
        return chiefHomes[macID]
    }

    /// Keeps `macID`'s Home as Chief's area (its chat dock left out), or forgets it.
    public func setChiefHome(_ home: Workspace?, chatDock: Set<Int>, macID: String) {
        let area = home.map { ChiefArea.strip($0, chatDock: chatDock) }
        guard chiefHomes[macID] != area else { return }
        chiefHomes[macID] = area
    }
}
