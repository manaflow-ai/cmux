public import CmuxNextDesign

/// How a workspace row shows what waits in it (Debug Settings `sidebar.rowBadge`). Leo and
/// Lawrence 2026-10-14: no count numbers on NEXT rows. The default follows T3 Code's thread list:
/// one small glyph says the most urgent state; the count reads in the hover card. Every style draws
/// in the trailing slot: nothing but the favicon or the user's icon draws in the leading slot
/// (Lawrence 2026-10-19). `stack` is Leo's alternative, one
/// glyph per pending item overlapping in the trailing slot; `trailing` keeps the count badge and
/// the trailing status glyph (the look before).
public nonisolated enum SidebarRowBadgeStyle: String, Sendable, CaseIterable, Hashable, TunableChoice {
    /// One glyph, the most urgent state, in the trailing slot (the case keeps its stored name).
    case corner
    /// Overlapping glyphs in the trailing slot, one per pending item, up to `SidebarRowBadgeStackCap`.
    case stack
    /// The count badge and the trailing status glyph.
    case trailing

    public var tunableTitle: String {
        switch self {
        case .corner: "One glyph (most urgent)"
        case .stack: "Glyph stack (one per item)"
        case .trailing: "Count and trailing glyph (before)"
        }
    }

    public static let tunable = Tunable<SidebarRowBadgeStyle>.choice(
        "sidebar.rowBadge", .sidebar, "Row badge",
        help: "How a workspace row shows unread items and agent states, at its end: one glyph for the most urgent state, a stack of glyphs, or the count with a trailing glyph.",
        default: .corner, code: "SidebarRowBadgeStyle.tunable")
}

/// A row's pending items, most urgent first: a failure, then a permission (or sign-in) request,
/// then a question, then work in progress, then each unread item (done). The one-glyph badge draws
/// the first; the stack draws up to `stackLimit` (`SidebarRowBadgeStackCap`) and leaves the rest to
/// the tooltip and hover card.
///
/// Unless `detailed` (`sidebar.detailedStatusIcons`, off by default), a row says one of two things
/// (Lawrence 2026-10-18: "it is working" or "it is blue and ready for me to look at it"): an error
/// (red), else needs you (yellow), else Ready, the blue done dot (unread, done), else Working, the
/// one spinner (Lawrence msg 11983). `items` then holds at most one state; `unreadCount` and
/// `pending` keep what the tooltip lists. A program opts its row in to the finer icons with an
/// OSC 7501 report (`SidebarWorkspace.activityFromProgram`, Lawrence msg 1351).
nonisolated struct WorkspaceRowBadges: Equatable {
    var items: [StatusIndicatorState]
    /// Every pending item, detailed, for the tooltip.
    var pending: [StatusIndicatorState]
    var unreadCount: Int
    var stackLimit: Int

    /// `rules` (a list's ``WorkspaceRowBadgeRules``) answers a question it has seen without asking Rust again.
    init(unread: UnreadState, activity: StatusIndicatorState, stackLimit: Int = SidebarRowBadgeStackCap.five.limit,
         detailed: Bool = true, rules: WorkspaceRowBadgeRules? = nil) {
        self.stackLimit = stackLimit
        let ask = { RowContentFFI.call(BadgesWire(unread, activity, detailed), as: Reply.self).map(WorkspaceRowBadgeRules.Lists.init) }
        let reply = if let rules { rules.badges.reply(.init(unread: unread, activity: activity, detailed: detailed), call: ask) } else { ask() }
        items = reply?.items ?? []
        pending = reply?.pending ?? []
        unreadCount = reply?.unreadCount ?? 0
    }

    /// The one state a row shows without detailed icons, one color per meaning (Lawrence msg 11983:
    /// "blue, orange/yellow for needs attention, and red for errors"): an error (red), else needs
    /// you (`waiting`, one yellow dot whatever it waits for), else Ready (`success`, the blue dot)
    /// for something unread or done, else the work in progress (its progress kept), else nothing.
    /// Never two dots (Leo 2026-10-21, on a blue dot beside "Needs you": "why ISN'T THIS JUST A
    /// YELLOW DOT!?"). The rule runs in Rust (`sidebar_row_content::badges::simple`).
    static func simple(_ items: [StatusIndicatorState], rules: WorkspaceRowBadgeRules? = nil) -> StatusIndicatorState? {
        struct Request: Encodable { let op = "simple"; var items: [RowStateWire] }
        struct Answer: Decodable { var state: RowStateWire? }
        let ask = { RowContentFFI.call(Request(items: items.map(RowStateWire.init)), as: Answer.self).map { WorkspaceRowBadgeRules.One(state: $0.state?.value) } }
        let kept = if let rules { rules.simple.reply(items, call: ask) } else { ask() }
        return kept?.state
    }

    /// Whether a row's badge going from `old` to `new` (the same workspace's) is its work finishing:
    /// a spinner (working or loading) showed and is gone, and a done glyph (`success`) shows. Only
    /// then do its done glyphs settle in (`RowBadgeView.configure(_:look:settles:)`).
    static func settles(from old: [StatusIndicatorState], to new: [StatusIndicatorState]) -> Bool {
        struct Request: Encodable { let op = "settles"; var old: [RowStateWire], new: [RowStateWire] }
        struct Answer: Decodable { var settles: Bool }
        let request = Request(old: old.map(RowStateWire.init), new: new.map(RowStateWire.init))
        return RowContentFFI.call(request, as: Answer.self)?.settles ?? false
    }

    var first: StatusIndicatorState? { items.first }
    var stacked: [StatusIndicatorState] { Array(items.prefix(stackLimit)) }
    /// The items the stack leaves to the hover card.
    var overflow: Int { max(0, items.count - stackLimit) }

    /// The states drawn on a workspace row's badge.
    /// In single-glyph (`corner`) mode, unread (`.success`, blue dot) takes priority over working/loading
    /// spinners even when OSC 7501 (`activityFromProgram`) or `sidebar.detailedStatusIcons` opts the row
    /// into detailed badges; error and needs-you still outrank both.
    func resolved(corner: Bool) -> [StatusIndicatorState] {
        guard corner else { return stacked }
        let hasHigherPriority = pending.contains {
            if case .error = $0 { return true }
            if case .waiting = $0 { return true }
            return false
        }
        if !hasHigherPriority, pending.contains(.success), pending.contains(where: { $0.isWorking || $0.isLoading }) {
            return [.success]
        }
        return first.map { [$0] } ?? []
    }

    private struct BadgesWire: Encodable {
        let op = "badges"
        var unread: String, count: Int?, activity: RowStateWire, detailed: Bool

        init(_ unread: UnreadState, _ activity: StatusIndicatorState, _ detailed: Bool) {
            switch unread {
            case .none: self.unread = "none"
            case .dot: self.unread = "dot"
            case let .count(n): (self.unread, count) = ("count", n)
            }
            (self.activity, self.detailed) = (RowStateWire(activity), detailed)
        }
    }

    fileprivate struct Reply: Decodable { var items, pending: [RowStateWire], unread_count: Int }
}

/// The row badge rules' answers, kept by a list for its row views (`SidebarRowViewPool.badgeRules`). Each row
/// configure asked Rust both rules again, two JSON round trips per row a scroll brings in (about 1.9 bridge calls
/// per configured row in a 1,500-workspace scroll, 2026-12-07), though the rules are pure: `badges` of the unread
/// state, the activity and `detailed`; `simple` of the pending list. A question seen before is answered from here,
/// so a scroll over rows in states already seen asks nothing. A failed call is not kept (``RustReplyCache``).
nonisolated final class WorkspaceRowBadgeRules: Sendable {
    struct Question: Hashable, Sendable { var unread: UnreadState, activity: StatusIndicatorState, detailed: Bool }
    struct Lists: Sendable {
        var items, pending: [StatusIndicatorState], unreadCount: Int
        fileprivate init(_ reply: WorkspaceRowBadges.Reply) {
            (items, pending, unreadCount) = (reply.items.map(\.value), reply.pending.map(\.value), reply.unread_count)
        }
    }
    /// `simple`'s answer; a row with nothing to say answers no state, which is kept too.
    struct One: Sendable { var state: StatusIndicatorState? }

    let badges = RustReplyCache<Question, Lists>()
    let simple = RustReplyCache<[StatusIndicatorState], One>()
}

/// How many glyphs the stack shows before the rest go to the tooltip and hover card (Debug
/// Settings `sidebar.rowBadgeStack`; Leo 2026-10-14: five, adjustable to 3 or 7).
public nonisolated enum SidebarRowBadgeStackCap: String, Sendable, CaseIterable, Hashable, TunableChoice {
    case three, five, seven

    public var limit: Int {
        switch self {
        case .three: 3
        case .five: 5
        case .seven: 7
        }
    }

    public var tunableTitle: String { "\(limit) glyphs" }

    public static let tunable = Tunable<SidebarRowBadgeStackCap>.choice(
        "sidebar.rowBadgeStack", .sidebar, "Row badge stack size",
        help: "How many glyphs the stack row badge shows before the rest read in the tooltip and hover card.",
        default: .five, code: "SidebarRowBadgeStackCap.tunable")
}

/// Debug Settings `sidebar.rowBadgePreview` (`SidebarTunables.rowBadgePreview`): a section of
/// sample rows with 1 to 7 pending items, so the row badges can be seen without real sessions.
/// The rows are placeholders: nothing selects, opens or closes them.
extension SidebarSection {
    static let rowBadgePreviewMachine = MachineID("row-badge-preview")

    /// The preview rows' section: row N has N pending items, one state (unread, then each that
    /// needs the user, then work) and N - 1 unread.
    public static func rowBadgePreview() -> [SidebarSection] {
        let machine = rowBadgePreviewMachine
        let states: [StatusIndicatorState] = [.idle, .waiting(kind: .permission), .waiting(kind: .question), .working, .error,
                                              .waiting(kind: .permission), .error]
        let rows = states.enumerated().map { index, state in
            let count = index + 1
            let unread = state == .idle ? count : count - 1
            var row = SidebarWorkspace(
                id: WorkspaceID("row-badge-preview-\(count)"), machineID: machine, title: count == 1 ? "1 item" : "\(count) items",
                kind: .terminal, unread: unread > 0 ? .count(unread) : .none, activity: state, rowState: .placeholder, isClosable: false)
            // Agent work shows only on a row whose agent is working (`WorkspaceRowContent.activity`).
            row.agentWorking = state == .working
            return SidebarNode.workspace(row)
        }
        return [SidebarSection(kind: .machine(SidebarMachine(id: machine, name: "Badge preview", kind: .server)), nodes: rows)]
    }
}
