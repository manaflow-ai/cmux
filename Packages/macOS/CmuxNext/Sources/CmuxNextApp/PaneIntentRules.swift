import CmuxNextFocus
import Foundation

/// A pane's tab strip intent decisions, asked of the layout reducer (`pane_intents_*` of
/// `cmux_layout_reducer_json`, cmux-layout-reducer pane_intents.rs, with its tests). The pane
/// gathers the facts and runs the commands, focus sends and view changes the answer names.
/// The pinned app FFI carries these ops; a nil answer (an FFI from before them) takes the
/// quiet answer each wrapper names.
nonisolated enum PaneIntentRules {
    struct StripChromeFacts: Encodable {
        var hidesTabBar: Bool, appWorkspace: Bool, pinnedDock: Bool, dockHidesTabBar: Bool
        var dockedWorkspaces: Bool, windowDockHidesTabBar: Bool
        var firstShownTab: String?, firstRecordTab: String?
    }
    struct StripChrome: Decodable {
        var homeChief = false, hidesStrip = false, verticalTabsRefused = false, keepsFirstTab = false, takesNewTabs = true
    }
    /// What the strip shows (quiet: the plain strip).
    static func stripChrome(_ facts: StripChromeFacts) -> StripChrome {
        FocusReducer.call("pane_intents_strip_chrome", facts, as: StripChrome.self) ?? StripChrome()
    }

    struct AfterApplyFacts: Encodable {
        var selectedNew: Bool, selected: String?, current: String?, selectedIsNewTabPage: Bool, selectedContentAlive: Bool
    }
    enum ShowSelection: String, Decodable { case present, showNow, nextFrame }
    /// How a strip apply shows the selection (quiet: the next frame).
    static func afterApply(_ facts: AfterApplyFacts) -> ShowSelection {
        struct Reply: Decodable { var show: ShowSelection }
        return FocusReducer.call("pane_intents_after_apply", facts, as: Reply.self)?.show ?? .nextFrame
    }

    struct SelectFacts: Encodable {
        var source: FocusEvent.Source, alreadySelected: Bool, hasWorkspace: Bool, viewChangeAllowed: Bool, personsAction: Bool
    }
    enum SelectRoute: String, Decodable { case focus, apply, drop }
    struct SelectPlan: Decodable {
        var timesSwitch = false, endsOpeners = false, personSelects = false, route = SelectRoute.drop
    }
    /// What a tab selection does (quiet: nothing).
    static func select(_ facts: SelectFacts) -> SelectPlan {
        FocusReducer.call("pane_intents_select", facts, as: SelectPlan.self) ?? SelectPlan()
    }

    enum SettleStep: String, Decodable { case none, reject, nextSnapshotAndRefresh, atSequence, nextSnapshot }
    struct ClosePlan: Decodable { var settle: SettleStep, resync: Bool }
    /// How a close settles once its commands answered (quiet: the next snapshot, and a resync).
    static func closeSettle(hasTransaction: Bool, failed: Bool, unknown: Bool, hasSequence: Bool) -> ClosePlan {
        struct Facts: Encodable { var hasTransaction: Bool, failed: Bool, unknown: Bool, hasSequence: Bool }
        let facts = Facts(hasTransaction: hasTransaction, failed: failed, unknown: unknown, hasSequence: hasSequence)
        return FocusReducer.call("pane_intents_close_settle", facts, as: ClosePlan.self)
            ?? ClosePlan(settle: hasTransaction ? .nextSnapshot : .none, resync: true)
    }

    enum WriteRoute: String, Decodable { case state, raw, refuse }
    /// Which pin write a daemon takes (quiet: refused).
    static func pin(servesStateResources: Bool, hasResource: Bool, tabMetadata: Bool) -> WriteRoute {
        struct Facts: Encodable { var servesStateResources: Bool, hasResource: Bool, tabMetadata: Bool }
        struct Reply: Decodable { var route: WriteRoute }
        let facts = Facts(servesStateResources: servesStateResources, hasResource: hasResource, tabMetadata: tabMetadata)
        return FocusReducer.call("pane_intents_pin", facts, as: Reply.self)?.route ?? .refuse
    }

    enum GroupCommand: String, Encodable {
        case collapse, move, add, remove, create, rename, setColor, newTab, ungroup, close, moveToNewWindow, save, unsave
    }
    struct GroupCommandPlan: Decodable { var label: String?, route: WriteRoute?, action: String?, newTabInGroup: Bool }
    /// A tab group command's daemon label and whether it takes the v2 `tab_group.*` path.
    static func groupCommand(_ command: GroupCommand, stateGroups: Bool) -> (label: String, v2: Bool) {
        struct Facts: Encodable { var command: GroupCommand, stateGroups: Bool }
        let plan = FocusReducer.call("pane_intents_group_command", Facts(command: command, stateGroups: stateGroups), as: GroupCommandPlan.self)
        return (plan?.label ?? "", plan?.route == .state)
    }

    enum Membership: String, Decodable { case keep, join, leave }
    /// The membership write after a drag moved a tab into `target` (quiet: keep).
    static func groupMembership(current: String?, target: String?, tabGroups: Bool) -> Membership {
        struct Facts: Encodable { var current: String?, target: String?, tabGroups: Bool }
        struct Reply: Decodable { var membership: Membership }
        return FocusReducer.call("pane_intents_group_membership", Facts(current: current, target: target, tabGroups: tabGroups), as: Reply.self)?.membership ?? .keep
    }
}
