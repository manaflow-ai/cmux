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
    nonisolated enum Shape: String, CaseIterable, Sendable {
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

    static let groupID = GroupID("hr-group")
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
        let group = SidebarGroup(id: Self.groupID, name: "Lane", color: .green, isCollapsed: collapsed, workspaces: members(count, shape))
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: [.group(group)])])
        let sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 600)
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()
        sidebar.list.reload(animated: false)
        let list = sidebar.list
        let header = try #require(list.rowViews[.group(Self.groupID)] as? GroupHeaderRowView, "fixture: the list drew no header for the group")
        let row = try #require(list.displayed.row(for: .group(Self.groupID)), "fixture: the layout has no row for the group")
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

    // MARK: - The one read answers what the separate reads answered

    /// The header's status as it was read before the one read (`statusRollUp` at cmux#77243), kept as the oracle.
    static func statusBefore(_ group: SidebarGroup, collapsed: Bool) -> StatusIndicatorState {
        var waiting = false, success = false, loading = false
        for workspace in group.workspaces {
            switch workspace.activity {
            case .error: return .error
            case .waiting: waiting = true
            case .busy, .working: loading = true
            case .idle, .paused, .success: break
            }
            if workspace.activity == .success { success = true }
            switch workspace.unread {
            case .none: break
            case .dot: success = true
            case let .count(n): if n > 0 { success = true }
            }
        }
        if waiting { return .waiting }
        if success { return .success }
        return collapsed && loading ? group.loadingActivity : .idle
    }

    /// The working and unread answer as it was read before (`hasBusyAndUnread` at cmux#77243), kept as the oracle.
    static func pairBefore(_ group: SidebarGroup, collapsed: Bool) -> Bool {
        guard collapsed else { return false }
        var success = false, loading = false
        for workspace in group.workspaces {
            switch workspace.activity {
            case .error, .waiting: return false
            case .busy, .working: loading = true
            case .success: success = true
            case .idle, .paused: break
            }
            switch workspace.unread {
            case .none: break
            case .dot: success = true
            case let .count(n): if n > 0 { success = true }
            }
        }
        return success && loading
    }

    /// What the header drew before (`SidebarBusyUnreadMark.resolveGroupHeader` at cmux#77243), kept as the oracle.
    static func drawnBefore(_ group: SidebarGroup, folded: Bool, details: GroupHeaderDetails, mark: SidebarBusyUnreadMark)
        -> (status: StatusIndicatorState, overlay: StatusIndicatorUnreadOverlay) {
        if folded, !details.otherStates, pairBefore(group, collapsed: folded) {
            let spinner = group.loadingActivity.isVisible ? group.loadingActivity : .working
            switch mark {
            case .dotInSpinner, .sideBySide: return (spinner, .centerDot)
            case .blueDot: return (.success, .none)
            case .blueSpinner: return (spinner, .tintSpinner)
            }
        }
        return (folded && details.otherStates ? group.aggregateActivity : statusBefore(group, collapsed: folded), .none)
    }

    /// Every state a member can be in for the header's rule: each activity it tells apart (loading with and without a
    /// known progress, which the spinner's choice reads) with each kind of unread.
    static let palette: [(activity: StatusIndicatorState, unread: UnreadState)] = {
        let activities: [StatusIndicatorState] = [.idle, .paused(progress: nil), .busy, .busy(progress: 0.4), .working, .working(progress: 0.6),
                                                  .waiting, .error, .success]
        let unreads: [UnreadState] = [.none, .dot, .count(0), .count(3)]
        return activities.flatMap { activity in unreads.map { (activity: activity, unread: $0) } }
    }()

    /// Every list of up to `size` palette states: the members of one group each (`group`).
    static func lists(upTo size: Int) -> [[Int]] {
        var lists: [[Int]] = [[]]
        var last: [[Int]] = [[]]
        for _ in 0 ..< size {
            last = last.flatMap { list in palette.indices.map { list + [$0] } }
            lists += last
        }
        return lists
    }

    /// A group of members in the palette states of `list`. A member's id falls as its place rises, so the spinner's
    /// last rule (the smallest id) never agrees with "the first member found" by accident.
    static func group(_ list: [Int]) -> SidebarGroup {
        let members = list.enumerated().map { place, state in
            SidebarWorkspace(id: WorkspaceID("hr-\(9 - place)"), title: "member \(place)", unread: palette[state].unread, activity: palette[state].activity)
        }
        return SidebarGroup(id: Self.groupID, name: "Lane", workspaces: members)
    }

    static func says(_ group: SidebarGroup) -> String {
        group.workspaces.map { "\($0.id.rawValue): \($0.activity) \($0.unread)" }.joined(separator: " | ")
    }

    @Test func theOneReadAnswersWhatTheSeparateReadsDid() {
        let lists = Self.lists(upTo: 3)
        var wrong: [String] = []
        for list in lists {
            let group = Self.group(list)
            for collapsed in [true, false] {
                let seen = group.headerRollUp(collapsed: collapsed)
                let status = Self.statusBefore(group, collapsed: collapsed), pair = Self.pairBefore(group, collapsed: collapsed)
                if seen.status != status || seen.busyAndUnread != pair {
                    wrong.append("collapsed \(collapsed) [\(Self.says(group))]: \(seen.status) \(seen.busyAndUnread), before \(status) \(pair)")
                }
                // The spinner, wherever a header draws it: a folded header no member failed in.
                if collapsed, status != .error, seen.loading != group.loadingActivity {
                    wrong.append("spinner [\(Self.says(group))]: \(seen.loading), before \(group.loadingActivity)")
                }
                if group.statusRollUp(collapsed: collapsed) != status || group.hasBusyAndUnread(collapsed: collapsed) != pair {
                    wrong.append("the two questions asked alone, collapsed \(collapsed) [\(Self.says(group))]")
                }
            }
        }
        print("GROUP-HEADER-RULE \(lists.count) groups of up to 3 members, folded and open: \(wrong.count) differ from the separate reads")
        #expect(wrong.isEmpty, "\(wrong.count) of \(lists.count * 2) differ; the first: \(wrong.prefix(3))")
    }

    @Test(arguments: SidebarBusyUnreadMark.allCases)
    func aHeaderDrawsWhatItDrewFromTheSeparateReads(_ mark: SidebarBusyUnreadMark) {
        let lists = Self.lists(upTo: 2)
        var wrong: [String] = []
        for list in lists {
            let group = Self.group(list)
            for folded in [true, false] {
                for details in [GroupHeaderDetails(), GroupHeaderDetails(otherStates: true)] {
                    let before = Self.drawnBefore(group, folded: folded, details: details, mark: mark)
                    // As the list asks: the answers of its one read brought along.
                    let seen = group.headerRollUp(collapsed: folded)
                    let brought = SidebarBusyUnreadMark.resolveGroupHeader(group, folded: folded, details: details, rollUp: seen.status,
                                                                           busyAndUnread: seen.busyAndUnread, spinner: seen.loading, mark: mark)
                    // As a caller with no answers asks: read from the group.
                    let own = SidebarBusyUnreadMark.resolveGroupHeader(group, folded: folded, details: details, rollUp: nil, busyAndUnread: nil, mark: mark)
                    // As a caller with the two answers and no spinner asks (the playground's sheets).
                    let pair = SidebarBusyUnreadMark.resolveGroupHeader(group, folded: folded, details: details, rollUp: seen.status,
                                                                        busyAndUnread: seen.busyAndUnread, mark: mark)
                    for (name, drawn) in [("brought", brought), ("own", own), ("pair", pair)] where drawn.status != before.status || drawn.overlay != before.overlay {
                        wrong.append("\(name), folded \(folded), other states \(details.otherStates) [\(Self.says(group))]: \(drawn), before \(before)")
                    }
                }
            }
        }
        print("GROUP-HEADER-DRAWN mark=\(mark.rawValue) \(lists.count) groups of up to 2 members: \(wrong.count) differ from what the separate reads drew")
        #expect(wrong.isEmpty, "\(wrong.count) differ; the first: \(wrong.prefix(3))")
    }
}
