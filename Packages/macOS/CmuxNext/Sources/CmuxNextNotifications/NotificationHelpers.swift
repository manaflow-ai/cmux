public import CmuxNextAgentPane
public import CmuxNextDaemon
public import CmuxNextSettings
public import Foundation

/// Pure notification helpers extracted from `NotificationCenterService` (unread ring calculation,
/// banner ID/machine parsing, feed handoff policy, and policy clearing checks).
public struct NotificationHelpers {
    public init() {}
    /// The bit a marked tab's ring generation carries, apart from notification ids.
    public static let markRingBase: UInt64 = 1 << 63
    /// The bit an agent's attention ring carries, apart from manual marks.
    public static let attentionRingBase: UInt64 = 1 << 62

    /// The machine a tab banner of another machine names (`cmux-notification-<id>@<machine>`, cmux#66086); nil: this Mac's.
    public static func bannerMachine(_ id: String?) -> String? {
        id.flatMap { $0.hasPrefix(DesktopNotifier.tabBannerPrefix) ? $0.split(separator: "@", maxSplits: 1).dropFirst().first.map(String.init) : nil }
    }

    /// A tab's banners, by machine: tab ids are each daemon's (a forked machine shares them).
    public static func bannerKey(_ tab: String, machine: String?) -> String {
        machine.map { "\($0)/\(tab)" } ?? tab
    }

    public static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    /// The first time the driver ran for `install` (ms), kept per Mac: open items from before it stay local.
    public static func handoffSince(_ install: String) -> UInt64 {
        let key = "feed.handoff.since.\(install)"
        if let stored = UserDefaults.standard.object(forKey: key) as? NSNumber { return stored.uint64Value }
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        UserDefaults.standard.set(NSNumber(value: now), forKey: key)
        return now
    }

    /// Builds the feed handoff policy from the current workspaces and window classification.
    @MainActor
    public static func feedHandoffPolicy(preferences: NotificationPreferences, workspaces: [WorkspaceModel],
                                         hasServices: Bool, isIncognito: (String) -> Bool, classified: Bool) -> FeedHandoffPolicy {
        var muted = preferences.mutedWorkspaces, normal = Set<String>()
        for workspace in workspaces {
            if muted.contains(workspace.id), let resource = workspace.resourceID { muted.insert(resource.rawValue) }
            guard !isIncognito(workspace.id) else { continue }
            let terminals = workspace.screens.flatMap(\.panes).flatMap(\.tabs).compactMap { $0.terminalResourceID?.rawValue }
            normal.formUnion([workspace.id] + [workspace.resourceID?.rawValue].compactMap { $0 } + terminals)
        }
        return FeedHandoffPolicy(preferences: preferences, mutedWorkspaces: muted, normalWindows: hasServices ? normal : nil, classified: classified)
    }

    /// The generation of `tab`'s unread ring, or nil when it draws none.
    @MainActor
    public static func unreadRing(of tab: TabModel, dismissed: UInt64, dismissedMark: UInt64, isAttentionHidden: Bool) -> UInt64? {
        guard tab.showsUnread else { return nil }
        if tab.hasUnread {
            let generation = tab.notification?.notification.rawValue ?? 1
            if generation > dismissed { return generation }
        }
        if tab.markedUnread, tab.markedUnreadGeneration > dismissedMark {
            return markRingBase | tab.markedUnreadGeneration
        }
        guard tab.attention != nil, !isAttentionHidden else { return nil }
        return markRingBase | attentionRingBase | (tab.attentionGeneration & ~(markRingBase | attentionRingBase))
    }

    /// Whether `trigger` clears every reason `tab`'s ring draws for under `preferences`.
    @MainActor
    public static func reads(_ trigger: NotificationTrigger, _ tab: TabModel, source: NotificationSource,
                             preferences: NotificationPreferences, finished: Bool) -> Bool {
        let policy = NotificationPolicy(prefs: preferences)
        return (tab.hasUnread || tab.attention != nil || tab.markedUnread || finished)
            && (!tab.hasUnread || policy.clears(trigger, for: source))
            && (!tab.markedUnread || trigger == .click)
            && (tab.attention == nil || policy.clears(trigger, for: .agent))
            && (!finished || policy.clears(trigger, for: .agent))
    }
}
