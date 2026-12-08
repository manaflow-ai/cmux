import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// What a group header's status mark costs, and where a band item takes its working and unread mark from.
///
/// A header is configured at every reload that reaches it and at every change of a member, and each configure reads
/// its members' states to choose the mark. The combined working and unread mark (cmux#77243) asked a second answer
/// of the same members, and its spinner twice more: a folded group of 1,500 with one member at work and one unread
/// read 6,000 member states per configure. One configure owes one read of each member, whatever it draws
/// (`group_status_reads`, large-session stress).
///
/// A band item (a pinned workspace's row) read the mark's tunable at every configure, also the ones that change
/// nothing. Its region's content already carries the mark: the item draws that one.
@MainActor @Suite(.serialized) struct GroupHeaderStatusReadsTests {
    /// What the group's members are doing: the cases the header's rule tells apart.
    enum Shape: String, CaseIterable, Sendable {
        /// One member at work and another with something unread: the combined mark.
        case busyAndUnread
        /// One member at work: the spinner.
        case loading
        /// One member with something unread: the blue dot.
        case unread
        /// Nothing to show.
        case idle
        /// The first member waits for the user: orange, and nothing below it counts.
        case waiting
        /// The first member failed: red, and no later member can change it.
        case failed
    }

    static let group = GroupID("hr-group")
    static let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)

    /// `count` members of one group in `shape`.
    static func members(_ count: Int, _ shape: Shape) -> [SidebarWorkspace] {
        (0 ..< count).map { index in
            var activity = StatusIndicatorState.idle
            var unread = UnreadState.none
            switch (shape, index) {
            case (.busyAndUnread, 0), (.loading, 0): activity = .working
            case (.busyAndUnread, 1), (.unread, 1): unread = .dot
            case (.waiting, 0): activity = .waiting
            case (.failed, 0): activity = .error
            default: break
            }
            return SidebarWorkspace(id: WorkspaceID("hr-\(index)"), title: "workspace \(index)", unread: unread, activity: activity)
        }
    }

    /// The member states one configure of the group's header read, through the list's own path
    /// (`SidebarListView.configure`): the configure changes nothing, so this is the cost of asking.
    static func reads(_ count: Int, _ shape: Shape, collapsed: Bool) throws -> Int {
        let group = SidebarGroup(id: Self.group, name: "Lane", color: .green, isCollapsed: collapsed, workspaces: members(count, shape))
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: [.group(group)])])
        let sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 600)
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()
        sidebar.list.reload(animated: false)
        let list = sidebar.list
        let header = try #require(list.rowViews[.group(Self.group)] as? GroupHeaderRowView, "fixture: the list drew no header for the group")
        let row = try #require(list.displayed.row(for: .group(Self.group)), "fixture: the layout has no row for the group")
        try #require(row.isCollapsed == collapsed, "fixture: the header's row is \(row.isCollapsed ? "folded" : "open")")
        _ = SidebarPerfCounters.report(reset: true)
        list.configure(header, row: row, animated: false)
        return SidebarPerfCounters.report(reset: true)["group_status_reads"] ?? 0
    }

    @Test(arguments: Shape.allCases, [40, 1_500])
    func aFoldedHeaderReadsEachMemberOnce(_ shape: Shape, _ count: Int) throws {
        let reads = try Self.reads(count, shape, collapsed: true)
        // A failed member ends the read where it stands: nothing outranks red.
        let once = shape == .failed ? 1 : count
        print("GROUP-HEADER-READS folded shape=\(shape.rawValue) members=\(count): one header configure read \(reads) member states, once each is \(once)")
        #expect(reads == once, "a folded header of \(count) members (\(shape.rawValue)) read \(reads) member states in one configure, once each is \(once)")
    }

    @Test(arguments: [40, 1_500])
    func anOpenHeaderReadsEachMemberOnce(_ count: Int) throws {
        let reads = try Self.reads(count, .busyAndUnread, collapsed: false)
        print("GROUP-HEADER-READS open shape=busyAndUnread members=\(count): one header configure read \(reads) member states, once each is \(count)")
        #expect(reads == count, "an open header of \(count) members read \(reads) member states in one configure")
    }

    /// A region of one band item at work with something unread, its content carrying `mark`.
    static func content(_ id: LayoutItemID, mark: SidebarBusyUnreadMark) -> SidebarRegionView.Content {
        var info = SidebarItemInfo(title: "pinned", symbol: "terminal")
        info.unreadDot = true
        info.activity = .working
        let section = LayoutSection(id: LayoutSectionID("sec_pinned"), region: .top, items: [LayoutItem(id: id, ref: .url("https://cmux.com/hr"))])
        var content = SidebarRegionView.Content(sections: [section], infos: [id: info], collapsed: [], look: SidebarSectionTunables.currentLook,
                                                metrics: .standard, drawsLines: false)
        content.busyUnreadMark = mark
        return content
    }

    @Test(arguments: SidebarBusyUnreadMark.allCases)
    func aBandItemDrawsTheMarkItsRegionCarries(_ mark: SidebarBusyUnreadMark) throws {
        let id = LayoutItemID("itm_hr")
        let region = SidebarRegionView(region: .top)
        region.frame = NSRect(x: 0, y: 0, width: 240, height: 200)
        region.update(Self.content(id, mark: .dotInSpinner), width: 240)
        let item = try #require(region.itemView(id), "fixture: the region drew no item")
        try #require(!item.style.isIconOnly && item.style != .favorite, "fixture: the item draws no trailing mark in this style")
        let first = SidebarBusyUnreadMark.dotInSpinner.resolve(spinner: .working, allowPair: item.style != .chip)
        #expect(item.rowBadge.states == first.states && item.rowBadge.unreadOverlay == first.overlay, "the item drew \(item.rowBadge.states)")

        // The content's mark alone changed: the item draws the new one, whatever the tunable says (its default here).
        region.update(Self.content(id, mark: mark), width: 240)
        let wanted = mark.resolve(spinner: .working, allowPair: item.style != .chip)
        #expect(item.rowBadge.states == wanted.states, "content mark \(mark.rawValue): the item drew \(item.rowBadge.states), wanted \(wanted.states)")
        #expect(item.rowBadge.look == wanted.look, "content mark \(mark.rawValue): the item's badge look")
        #expect(item.rowBadge.unreadOverlay == wanted.overlay, "content mark \(mark.rawValue): the item's unread overlay")

        // Selecting the item configures it again outside an update: still the region's mark.
        region.activeItem = id
        #expect(item.rowBadge.states == wanted.states && item.rowBadge.unreadOverlay == wanted.overlay,
                "content mark \(mark.rawValue): the selected item drew \(item.rowBadge.states)")
    }
}
