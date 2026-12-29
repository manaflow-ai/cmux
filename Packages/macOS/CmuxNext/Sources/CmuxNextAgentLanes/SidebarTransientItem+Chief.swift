public import CmuxNextAgentActivity
public import CmuxNextDesign
public import CmuxNextSidebar
import Foundation

/// The Chief in the sidebar (Leo 2026-10-20: talk to the Chief from the left side, next to the
/// workspaces, not only through Home). The Chief item is the `chief` built-in (off by default; Add
/// to Sidebar adds it, and it drags like any item); this reads its status from
/// the Chief home's acpmux and draws its subagents in client-only indented rows right under it.
///
/// The Chief's acpmux (`ChatsFeed.chiefTurnStates`) names its sessions by role: a turn is
/// `optchat-<home>-<n>`, a subagent `optchat-sub-<home>-a<n>`, a compactor `optchat-compact-…`.
/// The Chief needs you while any of its turns waits on a permission or question, works while one
/// runs, and is idle otherwise. Folded, the subagent rows hide the idle ones, so the list never folds away an
/// active one. A dead subagent (failed or lost) never draws under the Chief and counts on no badge: its work
/// ended, and nothing in the row can bring it back (cmux#65795: an October subagent whose resumed turn failed, and
/// a fork of it, sat under the Chief with a red mark and counted on its badge). The Chief pane's Subagents menu
/// still lists it, with its error.
extension SidebarTransientItem {
    private static let chiefSubagentPrefix = LayoutItemID.transientPrefix + "chief-sub:"

    /// The Chief subagent session a subagent row opens; nil for any other item.
    public static func chiefSubagentSession(_ id: LayoutItemID) -> String? {
        id.rawValue.hasPrefix(chiefSubagentPrefix) ? String(id.rawValue.dropFirst(chiefSubagentPrefix.count)) : nil
    }

    /// The Chief item's indicator and badge (the subagents that need a person).
    public static func chiefStatus(lanes: some Collection<AgentActivityLane>) -> (activity: StatusIndicatorState, badge: Int?) {
        var attention = 0
        var active: StatusIndicatorState?
        var newest: (number: Int, state: AgentActivityLane.State)?
        for lane in lanes {
            switch ChiefSessionRole(name: lane.name) {
            case .subagent:
                if lane.state == .input { attention += 1 }
            case .turn:
                if lane.state == .input { active = .waiting }
                else if lane.state == .working {
                    if active == nil { active = .working }
                } else if active == nil {
                    let number = lane.turnNumber ?? -1
                    if newest.map({ number > $0.number }) ?? true { newest = (number, lane.state) }
                }
            case .other: break
            }
        }
        return (active ?? newest.map { activity(of: $0.state) } ?? .idle, attention > 0 ? attention : nil)
    }

    /// The subagent rows under the Chief item, in order; none draw while the item is not in the
    /// sidebar. `showsIdle`: the list is unfolded, so idle subagents show too. `showsDead`: failed and lost
    /// subagents too (the Chief pane's Subagents menu); the sidebar never draws them.
    @MainActor
    public static func chiefSubagents(lanes: some Collection<AgentActivityLane>, showsIdle: Bool,
                                      showsDead: Bool = false) -> [SidebarTransientItem] {
        var visible: [(lane: AgentActivityLane, number: Int)] = []
        for lane in lanes where (showsIdle || lane.state != .idle) && (showsDead || !lane.isDead) && ChiefSessionRole(name: lane.name) == .subagent {
            visible.append((lane, lane.subagentNumber ?? .max))
        }
        visible.sort { ($0.number, $0.lane.name) < ($1.number, $1.lane.name) }
        var items: [SidebarTransientItem] = []
        items.reserveCapacity(visible.count)
        var anchors = chiefAnchors
        for (lane, _) in visible {
            var row = SidebarItemInfo(title: lane.subagentTitle, symbol: "person.crop.circle",
                                      brand: SidebarItemInfo.agentBrand(forHarness: lane.harness))
            row.agentColor = SidebarItemInfo.stableAgentColor(for: lane.id)
            if row.title.isEmpty { row.accessibilityTitle = ChiefToolStrings.subagent }
            row.activity = activity(of: lane.state)
            row.indent = 1
            // Each row draws right after the one before it, so the list keeps its order under the Chief.
            let item = SidebarTransientItem(id: LayoutItemID(chiefSubagentPrefix + lane.id), info: row, after: anchors, anchoredOnly: true)
            anchors = [item.item.ref]
            items.append(item)
        }
        return items
    }

    /// The rows the first subagent row draws under, best first: the Chief item, else the Home item, which is the
    /// Chief (the person, 2026-11-20: "replace home with chief").
    public static let chiefAnchors: [LayoutItemRef] = [.builtIn(.chief), SidebarLayoutDocument.homeRef, .builtIn(.home)]

    /// The Chief's status from its turns: waiting on you over working over idle. Only the newest
    /// turn's failure shows; an older turn that failed is history, not the Chief's state now.
    static func chiefActivity(turns: [AgentActivityLane]) -> StatusIndicatorState {
        if turns.contains(where: { $0.state == .input }) { return .waiting }
        if turns.contains(where: { $0.state == .working }) { return .working }
        let newest = turns.max { ($0.turnNumber ?? -1) < ($1.turnNumber ?? -1) }
        return newest.map { activity(of: $0.state) } ?? .idle
    }

    static func activity(of state: AgentActivityLane.State) -> StatusIndicatorState {
        switch state {
        case .working: .working
        case .input: .waiting
        case .failed, .lost: .error
        case .idle: .idle
        }
    }
}

/// What a session on the Chief's acpmux is, read from its name (optchat-chief's naming).
nonisolated enum ChiefSessionRole: Equatable {
    case turn, subagent, other

    init(name: String) {
        var copy = name
        self = copy.withUTF8 { bytes -> ChiefSessionRole in
            let n = bytes.count
            guard n >= 9,
                  bytes[0] == 0x6F, bytes[1] == 0x70, bytes[2] == 0x74, bytes[3] == 0x63,
                  bytes[4] == 0x68, bytes[5] == 0x61, bytes[6] == 0x74, bytes[7] == 0x2D else { return .other }
            var dash2 = 8
            while dash2 < n, bytes[dash2] != 0x2D { dash2 += 1 }
            guard dash2 < n else { return .other }
            let seg1Len = dash2 - 8
            if seg1Len == 3 && bytes[8] == 0x73 && bytes[9] == 0x75 && bytes[10] == 0x62 {
                return .subagent
            }
            // `optchat-<home>-<n>`, or `-<n>-<m>` when acpmux deduped a taken name (optchat-chief's
            // `is_turn_name`): a turn; `optchat-compact-…` and the rest are not.
            if seg1Len == 7 && bytes[8] == 0x63 && bytes[9] == 0x6F && bytes[10] == 0x6D &&
                bytes[11] == 0x70 && bytes[12] == 0x61 && bytes[13] == 0x63 && bytes[14] == 0x74 {
                return .other
            }
            let num1Start = dash2 + 1
            var dash3 = num1Start
            while dash3 < n, bytes[dash3] != 0x2D { dash3 += 1 }
            guard Self.parseASCIIInt(bytes, start: num1Start, end: dash3) != nil else { return .other }
            if dash3 == n { return .turn }
            let num2Start = dash3 + 1
            for k in num2Start..<n where bytes[k] == 0x2D { return .other }
            return Self.parseASCIIInt(bytes, start: num2Start, end: n) != nil ? .turn : .other
        }
    }

    static func parseASCIIInt(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Int? {
        guard start < end else { return nil }
        var i = start
        var negative = false
        if bytes[i] == 0x2B {
            i += 1
        } else if bytes[i] == 0x2D {
            negative = true
            i += 1
        }
        guard i < end else { return nil }
        var value: Int = 0
        while i < end {
            let b = bytes[i]
            guard b >= 0x30 && b <= 0x39 else { return nil }
            let digit = Int(b - 0x30)
            let (mul, o1) = value.multipliedReportingOverflow(by: 10)
            if o1 { return nil }
            let (next, o2) = negative ? mul.subtractingReportingOverflow(digit) : mul.addingReportingOverflow(digit)
            if o2 { return nil }
            value = next
            i += 1
        }
        return value
    }
}

extension AgentActivityLane {
    /// The session failed or its agent is gone: its work ended.
    nonisolated var isDead: Bool { state == .failed || state == .lost }

    /// A turn session's number (`optchat-<home>-<n>`, `-<m>` after it when acpmux deduped the name).
    nonisolated var turnNumber: Int? {
        var copy = name
        return copy.withUTF8 { bytes in
            let n = bytes.count
            var i = 0
            var seg = 0
            while i < n {
                while i < n, bytes[i] == 0x2D { i += 1 }
                guard i < n else { return nil }
                let start = i
                while i < n, bytes[i] != 0x2D { i += 1 }
                if seg == 2 { return ChiefSessionRole.parseASCIIInt(bytes, start: start, end: i) }
                seg += 1
            }
            return nil
        }
    }

    /// A subagent's number (`optchat-sub-<home>-a<n>`, `-<m>` after it when acpmux deduped the name).
    nonisolated var subagentNumber: Int? {
        var copy = name
        let fast: Int?? = copy.withUTF8 { bytes in
            let n = bytes.count
            var i = 0
            var seg = 0
            while i < n {
                while i < n, bytes[i] == 0x2D { i += 1 }
                guard i < n else { return .some(nil) }
                let start = i
                while i < n, bytes[i] != 0x2D { i += 1 }
                if seg == 3 {
                    guard i - start > 1, bytes[start] == 0x61 else { return .some(nil) }
                    if bytes[start + 1] >= 0x80 { return nil }
                    return .some(ChiefSessionRole.parseASCIIInt(bytes, start: start + 1, end: i))
                }
                seg += 1
            }
            return .some(nil)
        }
        if let fast { return fast }
        let parts = name.split(separator: "-")
        guard parts.count > 3, parts[3].first == "a" else { return nil }
        return Int(parts[3].dropFirst())
    }

    /// The subagent's task title (acpmux's title when it has one of its own). An untitled child
    /// leaves its row title empty because the Chief header already labels this list; its icon and
    /// accessibility label carry the type (Leo 2026-10-29).
    nonisolated var subagentTitle: String {
        guard title != name, let task = title.chiefTaskTitle else { return "" }
        return task
    }
}
