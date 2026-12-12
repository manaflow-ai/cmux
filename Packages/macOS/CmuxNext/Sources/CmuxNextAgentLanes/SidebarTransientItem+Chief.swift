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
        let subagents = lanes.filter { ChiefSessionRole(name: $0.name) == .subagent }
            .sorted { ($0.subagentNumber ?? .max, $0.name) < ($1.subagentNumber ?? .max, $1.name) }
        var items: [SidebarTransientItem] = []
        var anchors = chiefAnchors
        for lane in subagents where (showsIdle || lane.state != .idle) && (showsDead || !lane.isDead) {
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
        let parts = name.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.first == "optchat", parts.count >= 3 else { self = .other; return }
        if parts[1] == "sub" { self = .subagent; return }
        // `optchat-<home>-<n>`, or `-<n>-<m>` when acpmux deduped a taken name (optchat-chief's
        // `is_turn_name`): a turn; `optchat-compact-…` and the rest are not.
        let numbers = parts.dropFirst(2)
        self = parts[1] != "compact" && numbers.count <= 2 && numbers.allSatisfy { Int($0) != nil } ? .turn : .other
    }
}

extension AgentActivityLane {
    /// The session failed or its agent is gone: its work ended.
    nonisolated var isDead: Bool { state == .failed || state == .lost }

    /// A turn session's number (`optchat-<home>-<n>`, `-<m>` after it when acpmux deduped the name).
    nonisolated var turnNumber: Int? {
        let parts = name.split(separator: "-")
        return parts.count > 2 ? Int(parts[2]) : nil
    }

    /// A subagent's number (`optchat-sub-<home>-a<n>`, `-<m>` after it when acpmux deduped the name).
    nonisolated var subagentNumber: Int? {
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
