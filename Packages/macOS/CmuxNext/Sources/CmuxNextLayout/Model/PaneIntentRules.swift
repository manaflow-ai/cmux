import Foundation

/// A pane's tab strip intent decisions, asked of the layout reducer (`pane_intents_*` of
/// `cmux_layout_reducer_json`, cmux-layout-reducer pane_intents.rs, with its tests). The pane
/// gathers the facts and runs the commands, focus sends and view changes the answer names.
/// A nil answer (an app FFI from before the ops) takes the quiet answer each rule names.
public nonisolated struct PaneIntentRules {
    public nonisolated init() {}
    public struct StripChrome: Decodable, Sendable {
        public var homeChief = false, hidesStrip = false, verticalTabsRefused = false, keepsFirstTab = false, takesNewTabs = true
    }

    /// What a pane's strip shows (quiet: the plain strip). `dockHidesTabBar`: its pinned dock column
    /// holds one shown tab or none; `windowDockHidesTabBar`: its window dock is in the no-tab-bar mode.
    public static func stripChrome(hidesTabBar: Bool, settingHidesStrip: Bool = false, appWorkspace: Bool, pinnedDock: Bool, dockHidesTabBar: Bool,
                                   dockedWorkspaces: Bool, windowDockHidesTabBar: Bool,
                                   firstShownTab: String?, firstRecordTab: String?) -> StripChrome {
        struct Facts: Encodable {
            var hidesTabBar, settingHidesStrip, appWorkspace, pinnedDock, dockHidesTabBar, dockedWorkspaces, windowDockHidesTabBar: Bool
            var firstShownTab, firstRecordTab: String?
        }
        let facts = Facts(hidesTabBar: hidesTabBar, settingHidesStrip: settingHidesStrip, appWorkspace: appWorkspace, pinnedDock: pinnedDock, dockHidesTabBar: dockHidesTabBar,
                          dockedWorkspaces: dockedWorkspaces, windowDockHidesTabBar: windowDockHidesTabBar,
                          firstShownTab: firstShownTab, firstRecordTab: firstRecordTab)
        return LayoutRules.call("pane_intents_strip_chrome", facts) ?? StripChrome()
    }

    public enum ShowSelection: String, Decodable, Sendable { case present, showNow, nextFrame }

    /// How a strip apply shows the selection (quiet: the next frame). `selectedIsNewTabPage`: the
    /// selection is a New Tab page; `selectedContentAlive`: its view exists.
    public static func afterApply(selectedNew: Bool, selected: String?, current: String?,
                                  selectedIsNewTabPage: Bool, selectedContentAlive: Bool) -> ShowSelection {
        struct Facts: Encodable { var selectedNew: Bool, selected, current: String?, selectedIsNewTabPage, selectedContentAlive: Bool }
        struct Reply: Decodable { var show: ShowSelection }
        let facts = Facts(selectedNew: selectedNew, selected: selected, current: current,
                          selectedIsNewTabPage: selectedIsNewTabPage, selectedContentAlive: selectedContentAlive)
        return (LayoutRules.call("pane_intents_after_apply", facts) as Reply?)?.show ?? .nextFrame
    }

    public enum SelectRoute: String, Decodable, Sendable { case focus, apply, drop }
    public struct SelectPlan: Decodable, Sendable {
        public var timesSwitch = false, endsOpeners = false, personSelects = false, route = SelectRoute.drop
    }

    /// What a tab selection does (quiet: nothing). `source`: the `FocusEvent.Source` raw value.
    public static func select(source: String, alreadySelected: Bool, hasWorkspace: Bool,
                              viewChangeAllowed: Bool, personsAction: Bool) -> SelectPlan {
        struct Facts: Encodable { var source: String, alreadySelected, hasWorkspace, viewChangeAllowed, personsAction: Bool }
        let facts = Facts(source: source, alreadySelected: alreadySelected, hasWorkspace: hasWorkspace,
                          viewChangeAllowed: viewChangeAllowed, personsAction: personsAction)
        return LayoutRules.call("pane_intents_select", facts) ?? SelectPlan()
    }

    public enum SettleStep: String, Decodable, Sendable { case none, reject, nextSnapshotAndRefresh, atSequence, nextSnapshot }
    public struct ClosePlan: Decodable, Sendable { public var settle: SettleStep, resync: Bool }

    /// How a close settles once its commands answered (quiet: the next snapshot, and a resync).
    public static func closeSettle(hasTransaction: Bool, failed: Bool, unknown: Bool, hasSequence: Bool) -> ClosePlan {
        struct Facts: Encodable { var hasTransaction, failed, unknown, hasSequence: Bool }
        let facts = Facts(hasTransaction: hasTransaction, failed: failed, unknown: unknown, hasSequence: hasSequence)
        return LayoutRules.call("pane_intents_close_settle", facts) ?? ClosePlan(settle: hasTransaction ? .nextSnapshot : .none, resync: true)
    }

    public enum WriteRoute: String, Decodable, Sendable { case state, raw, refuse }

    /// Which pin write a daemon takes: `tab.pin` on state resources, else `tab-metadata` (quiet: refused).
    public static func pin(servesStateResources: Bool, hasResource: Bool, tabMetadata: Bool) -> WriteRoute {
        struct Facts: Encodable { var servesStateResources, hasResource, tabMetadata: Bool }
        struct Reply: Decodable { var route: WriteRoute }
        let facts = Facts(servesStateResources: servesStateResources, hasResource: hasResource, tabMetadata: tabMetadata)
        return (LayoutRules.call("pane_intents_pin", facts) as Reply?)?.route ?? .refuse
    }

    /// A tab group command (`TabGroupCommand`, and the strip's collapse, move and membership intents).
    public enum GroupCommand: String, Encodable, Sendable {
        case collapse, move, add, remove, create, rename, setColor, newTab, ungroup, close, moveToNewWindow, save, unsave
    }

    /// `command`'s daemon label and whether it takes the v2 `tab_group.*` path. `stateGroups`: the
    /// daemon serves state resources and the pane has a resource id.
    public static func groupCommand(_ command: GroupCommand, stateGroups: Bool) -> (label: String, v2: Bool) {
        struct Facts: Encodable { var command: GroupCommand, stateGroups: Bool }
        struct Plan: Decodable { var label: String?, route: WriteRoute? }
        let plan: Plan? = LayoutRules.call("pane_intents_group_command", Facts(command: command, stateGroups: stateGroups))
        return (plan?.label ?? command.rawValue, plan?.route == .state)
    }

    public enum Membership: String, Decodable, Sendable { case keep, join, leave }

    /// The membership write after a drag moved a tab into `target` (nil: no group). Quiet: keep.
    public static func groupMembership(current: String?, target: String?, tabGroups: Bool) -> Membership {
        struct Facts: Encodable { var current, target: String?, tabGroups: Bool }
        struct Reply: Decodable { var membership: Membership }
        return (LayoutRules.call("pane_intents_group_membership", Facts(current: current, target: target, tabGroups: tabGroups)) as Reply?)?.membership ?? .keep
    }
}
