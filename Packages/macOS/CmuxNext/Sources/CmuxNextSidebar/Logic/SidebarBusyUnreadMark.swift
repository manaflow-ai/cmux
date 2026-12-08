public import CmuxNextDesign

/// How a sidebar workspace row, pinned row, or collapsed group header draws when it is both
/// actively working (spinner) and has unread output (blue dot), with no higher-priority error or
/// needs-you state (`sidebar.busyUnreadMark`).
///
/// Before: an OSC 7501 working row (`activityFromProgram`) switched badges into detailed mode where
/// working ranked above unread, showing only a grey spinner while its group header rolled up the
/// blue unread dot. Every mode here keeps the unread cue visible on the row itself, matching the
/// group header and Shift-Command-U.
public nonisolated enum SidebarBusyUnreadMark: String, Sendable, CaseIterable, Hashable, TunableChoice {
    /// Default: rotating spinner with a centered blue unread dot inside the ring.
    case dotInSpinner
    /// Blue unread dot overrides the spinner until the unread output is read.
    case blueDot
    /// Rotating spinner drawn in the unread blue color.
    case blueSpinner
    /// Rotating spinner beside the blue unread dot (dot centered on the trailing column).
    case sideBySide

    public var tunableTitle: String {
        switch self {
        case .dotInSpinner: "Blue dot inside spinner"
        case .blueDot: "Blue dot overrides spinner"
        case .blueSpinner: "Blue spinner"
        case .sideBySide: "Spinner beside blue dot"
        }
    }

    public static let tunable = Tunable<SidebarBusyUnreadMark>.choice(
        "sidebar.busyUnreadMark", .sidebar, "Working and unread mark",
        help: "How a sidebar row or collapsed group shows both active work and unread output at the same time.",
        default: .dotInSpinner, code: "SidebarBusyUnreadMark.tunable")

    /// Resolved badge drawing for a row that is simultaneously spinning (`spinner`) and unread.
    /// When `allowPair` is false (e.g., a single-glyph leading slot), `.sideBySide` falls back to `.dotInSpinner`.
    @MainActor
    func resolve(spinner: StatusIndicatorState, allowPair: Bool = true)
        -> (states: [StatusIndicatorState], look: RowBadgeView.Look, overlay: StatusIndicatorUnreadOverlay) {
        switch self {
        case .dotInSpinner:
            return ([spinner], .plain, .centerDot)
        case .blueDot:
            return ([.success], .plain, .none)
        case .blueSpinner:
            return ([spinner], .plain, .tintSpinner)
        case .sideBySide:
            return allowPair ? ([spinner, .success], .pair, .none) : ([spinner], .plain, .centerDot)
        }
    }

    /// Resolves a workspace row's badge states, look, and unread overlay from its pending states.
    @MainActor
    static func resolveWorkspaceRow(_ badges: WorkspaceRowBadges, corner: Bool, detailed: Bool, statusLeads: Bool,
                                    mark: SidebarBusyUnreadMark = tunable.value)
        -> (states: [StatusIndicatorState], look: RowBadgeView.Look, overlay: StatusIndicatorUnreadOverlay) {
        if corner || !detailed,
           !badges.pending.contains(where: { if case .error = $0 { true } else if case .waiting = $0 { true } else { false } }),
           badges.pending.contains(.success),
           let spinner = badges.pending.first(where: RowBadgeView.isSpinner) {
            return mark.resolve(spinner: spinner, allowPair: !statusLeads)
        }
        let states = corner ? badges.first.map { [$0] } ?? [] : badges.stacked
        return (states, states.count > 1 ? .stack : .plain, .none)
    }

    /// Applies the trailing mark to a band item (`SidebarItemRowView`) without growing that view's type.
    @MainActor
    static func applyBandItem(_ info: SidebarItemInfo, style: SidebarItemRowView.Style, unreadState: UnreadState,
                              rowBadge: RowBadgeView, badge: UnreadBadgeView, activity: StatusIndicatorView,
                              mark: SidebarBusyUnreadMark) {
        let trailingDot = info.unreadDot && !style.isIconOnly && style != .favorite
        badge.notificationDot = info.unreadDot
        badge.configure(trailingDot ? .none : unreadState)
        if trailingDot, RowBadgeView.isSpinner(info.activity) {
            let resolved = mark.resolve(spinner: info.activity, allowPair: style != .chip)
            rowBadge.configure(resolved.states, look: resolved.look, unreadOverlay: resolved.overlay)
            activity.configure(.idle)
        } else {
            rowBadge.configure(trailingDot ? [.success] : [], look: .plain)
            activity.configure(info.activity, style: info.activityStyle)
        }
    }

    /// Resolves a group header's status and unread overlay, combining work and unread on collapsed headers.
    ///
    /// `rollUp`, `busyAndUnread` and `spinner` are the answers of a read of the members the caller already made
    /// (`SidebarGroup.headerRollUp` of the header's subtree); what is nil is read from `group`'s own members, once
    /// for all of them.
    @MainActor
    static func resolveGroupHeader(_ group: SidebarGroup, folded: Bool, details: GroupHeaderDetails,
                                   rollUp: StatusIndicatorState?, busyAndUnread: Bool?, spinner: StatusIndicatorState? = nil,
                                   mark: SidebarBusyUnreadMark = tunable.value)
        -> (status: StatusIndicatorState, overlay: StatusIndicatorUnreadOverlay) {
        // `sidebar.detailedStatusIcons`: a folded header shows its members' strongest state, never the combined mark.
        if folded, details.otherStates { return (group.aggregateActivity, .none) }
        let own = rollUp == nil || (folded && busyAndUnread == nil) ? group.headerRollUp(collapsed: folded) : nil
        guard folded, busyAndUnread ?? own?.busyAndUnread ?? false else { return (rollUp ?? own?.status ?? .idle, .none) }
        // A read that met a failed member stopped there and names no spinner: only a caller's own `busyAndUnread` gets here then.
        let loading = spinner ?? (own?.status == .error ? nil : own?.loading) ?? group.loadingActivity
        let shown = loading.isVisible ? loading : .working
        switch mark {
        case .dotInSpinner, .sideBySide: return (shown, .centerDot)
        case .blueDot: return (.success, .none)
        case .blueSpinner: return (shown, .tintSpinner)
        }
    }
}
