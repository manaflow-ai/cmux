import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Observation
import Testing

/// A sidebar list over a row feed, wired as the app wires them (`SidebarRowFeed.draws(in:)`): the feed's window is
/// the rows the list draws, the list asks the feed for a row before it draws it, and the feed's patches reach the
/// list through the model (`SidebarModel.patchWorkspaces`, or the sections set again when a patch moves rows, as
/// `SidebarRows.patch` does). Each row reads one value every row shares (`Shared.theme`) and its own cell. The feed's
/// frames run only in ``frame()``, and ``maps`` counts row maps, so a test counts work and waits on no clock.
@MainActor final class SidebarRowWindowFixture {
    static let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
    static let group = GroupID("g")

    /// Read by every row.
    @Observable final class Shared { var theme = 0 }
    /// Read by one row.
    @Observable final class Cell {
        var title: String
        var unread = 0
        var needsYou = false
        init(_ title: String) { self.title = title }
    }

    final class Frames { var work: [@MainActor @Sendable () -> Void] = [] }
    let frames = Frames()
    let shared = Shared()
    let cells: [WorkspaceID: Cell]
    /// The rows the next pass lists, in order.
    var ids: [WorkspaceID]
    /// The rows of the group "g" (by their place in `ids` at the start), nil for loose rows only.
    let grouped: Set<WorkspaceID>
    let collapsed: Bool
    let model: SidebarModel
    let sidebar: SidebarView
    let window: NSWindow
    private(set) var feed: SidebarRowFeed!
    private var live: [SidebarSection] = []
    private var places = SidebarSection.RowPlaces()
    private(set) var maps = 0
    /// A patch moved rows: the list lays out again after the frame's work, as the app's render does.
    private var moved = false
    var list: SidebarListView { sidebar.list }

    /// `rows` workspaces in a sidebar 1,600 points tall; `group`: the rows that are members of one group, `collapsed`.
    init(rows: Int, group: Range<Int>? = nil, collapsed: Bool = true, configure: (SidebarModel) -> Void = { _ in }) throws {
        _ = NSApplication.shared
        let ids = (0..<rows).map { WorkspaceID(String(format: "w%04d", $0)) }
        self.ids = ids
        cells = Dictionary(uniqueKeysWithValues: ids.map { ($0, Cell("title \($0.rawValue)")) })
        grouped = Set(group.map { Array(ids[$0]) } ?? [])
        self.collapsed = collapsed
        model = SidebarModel(sections: [], activeWorkspaceID: nil)
        configure(model)
        sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.frame = NSRect(x: 0, y: 0, width: 240, height: 1_600)
        window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 480, height: 1_600), styleMask: [.titled],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(sidebar)
        sidebar.layoutSubtreeIfNeeded()
        let frames = frames
        feed = SidebarRowFeed(schedule: { frames.work.append($0) })
        feed.onChange = { [unowned self] in self.patch($0) }
        feed.draws(in: sidebar)
        pass()
        try #require(list.enclosingScrollView?.contentView.bounds.height ?? 0 > 0, "the list has no viewport")
        _ = settle()
    }

    /// The row of `id` as its store has it now.
    private func row(_ id: WorkspaceID) -> SidebarWorkspace {
        maps += 1
        let cell = cells[id]
        var row = SidebarWorkspace(id: id, machineID: .local, title: title(id), unread: (cell?.unread ?? 0) > 0 ? .count(cell?.unread ?? 0) : .none)
        row.agentChip = cell?.needsYou == true ? .needsYou : nil
        return row
    }

    /// The title row `id` shows when it is current.
    func title(_ id: WorkspaceID) -> String { "\(cells[id]?.title ?? "") theme \(shared.theme)" }

    /// The structural pass, its fill and the list's reload: every listed row named, the new ones mapped.
    func pass() {
        feed.beginPass(inputs: 0)
        var nodes: [SidebarNode] = [], members: [SidebarWorkspace] = []
        for id in ids {
            let row = feed.row(id, machine: .local) { [unowned self] in self.row(id) }
            if grouped.contains(id) {
                members.append(row)
                if members.count == grouped.count {
                    nodes.append(.group(SidebarGroup(id: Self.group, name: "Group", color: .blue, isCollapsed: collapsed, workspaces: members)))
                }
            } else {
                nodes.append(.workspace(row))
            }
        }
        live = feed.fill([SidebarSection(kind: .machine(Self.machine), nodes: nodes)])
        places = .init()
        model.setSections(live)
        list.reload(animated: false)
    }

    /// A feed patch, as `SidebarRows.patch` lands it: in place, or the sections set again when it moves rows.
    private func patch(_ changed: [SidebarWorkspace]) {
        places.patch(changed, in: &live)
        guard !model.patchWorkspaces(changed) else { return }
        model.setSections(live)
        moved = true
    }

    /// One display frame: the work scheduled before it (the feed's flush). The rows it mapped.
    @discardableResult func frame() -> Int {
        let before = maps, work = frames.work
        frames.work.removeAll()
        for item in work { item() }
        showMoved()
        return maps - before
    }

    /// The reload a moving patch asked for (the app: `SidebarView.renderInFrame`, before the frame's commit).
    func showMoved() {
        guard moved else { return }
        moved = false
        list.reload(animated: false)
    }

    /// The rows that wait in the feed, in the list's order.
    var waiting: [WorkspaceID] { ids.filter { feed.waits($0) } }

    /// The workspaces the feed's window draws.
    var windowRows: Set<WorkspaceID> { Set(list.windowWorkspaces().drawn) }

    /// Frames until no work is left: the rows each mapped.
    func settle() -> [Int] {
        var perFrame: [Int] = []
        while !frames.work.isEmpty, perFrame.count < 1_000 { perFrame.append(frame()) }
        return perFrame
    }

    /// The workspaces whose row view shows a row other than its store's: what the person would see stale.
    func staleViews() -> [String] {
        var stale: [String] = []
        for (key, view) in list.rowViews {
            guard case let .workspace(id) = key, let shown = (view as? WorkspaceRowView)?.lastConfiguration?.0 else { continue }
            if shown.title != title(id) { stale.append("\(id.rawValue) shows \"\(shown.title)\"") }
        }
        return stale.sorted()
    }

    /// The workspaces that have a row view.
    var drawn: Set<WorkspaceID> {
        Set(list.rowViews.keys.compactMap { if case let .workspace(id) = $0 { id } else { nil } })
    }

    /// Scrolls so row `id` is the first in view, as a drag of the scroller does.
    func scroll(to id: WorkspaceID) throws {
        let row = try #require(list.displayed.row(for: .workspace(id)), "\(id.rawValue) has no row")
        list.scrollClip(to: row.y, animated: false)
        showMoved()
        try #require(list.rowViews[.workspace(id)] is WorkspaceRowView, "\(id.rawValue) has no view after the scroll")
    }

    /// The unread total the group's header draws.
    func headerUnread() throws -> UnreadState {
        try #require(list.rowViews[.group(Self.group)] as? GroupHeaderRowView, "the group's header has no view").debugBadge
    }
}
