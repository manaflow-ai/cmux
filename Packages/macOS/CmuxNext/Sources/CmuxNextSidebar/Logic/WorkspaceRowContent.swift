public import CmuxNextDesign
public import Foundation

/// What one workspace row draws (SIDEBAR-ROWS-MINIMAL-AND-CUSTOMIZABLE): the
/// one place that turns a workspace's facts and `sidebar.workspaceRow.*`
/// into row content. The layout sizes the row from it and the row view draws
/// only what it says, so no other code adds a line, a count or a badge.
///
/// The working-indicator slot: `showsWorking` is true while some tab has
/// agent work (an acpmux turn, a hook or OSC 7501 `working`:
/// `SidebarWorkspace.agentWorking`) and the `working` element is on. The
/// status glyph then draws the working dots (`StatusIndicatorState.working`);
/// a stronger state of the workspace (waiting, error) takes the one slot.
public nonisolated struct WorkspaceRowContent: Hashable, Sendable {
    /// Draw the user's icon (nil when the user set none or turned icons off).
    public var icon: WorkspaceIcon?
    /// The workspace's color as the row's glass tint, leading rail or full fill (`workspaceColors.indicatorStyle`,
    /// #25653); nil for the dot style, an uncolored workspace or `sidebar.showColors` off.
    public var rowColor: GroupColor?
    /// How `rowColor` draws: `.glass`, `.leftRail` or `.fill` (`.dot` draws it as the icon instead).
    public var colorStyle: WorkspaceColorIndicatorStyle = .dot
    /// How a `.leftRail` row draws `rowColor`: its bar, wash and title tint (``WorkspaceRailLook/standard`` in the app).
    public var railLook = WorkspaceRailLook.standard
    /// The second line: the shown second-line elements in order, joined.
    public var detail: String?
    /// The normalized custom title; nil retains every legacy row behavior.
    public var titleParts: [TitlePart]?
    /// The tab count, when that element is on.
    public var tabCount: Int?
    /// The pull request / CI badge text, when that element is on.
    public var badge: String?
    /// The status glyph: attention states (waiting, error, success) always;
    /// busy or paused only for an agent turn with `working` on, or with
    /// `progress` on.
    public var activity: StatusIndicatorState
    /// The bar under the row, when `progress` is on: a measured fraction or
    /// an error only. An indeterminate report draws no bar; the status glyph
    /// already says the workspace works (Lawrence 2026-10-13 and 2026-10-18:
    /// the full-width line under every busy row read as a stray underline).
    public var progress: SidebarProgress?
    /// The agent-working indicator slot (WORKING-AND-LOADING-INDICATORS).
    public var showsWorking: Bool
    /// The row badge draws each state apart (`sidebar.detailedStatusIcons`): working, waiting,
    /// error, done. Off (the default), it draws Working or Ready only (`WorkspaceRowBadges`).
    public var detailedStatus = false
    /// The status mark draws in the leading icon slot, before the title (`sidebar.workspaceRow.statusPlacement`
    /// `leading`); the row keeps that slot while idle so the title never moves. Off, it draws on the trailing column.
    public var statusLeads = false
    /// An expanded row (`sidebar.density`): its trailing marks sit on the title's line.
    public var expanded = false
    /// Expanded rows: the time since the last change, on the title's line.
    public var time: String?
    /// Expanded rows: a third line (the computer, the pull request).
    public var meta: String?
    /// A one-line status on an otherwise one-line compact row (one reported entry, or the hooks'
    /// status line), drawn dim on the right of the name's line so the row keeps its height
    /// (Thunderdome 2026-10-14). The hover card lists every entry.
    public var trailingStatus: String?
    /// What the name's line ends with: an expanded row's age, else a one-line status.
    public var trailingText: String? { time ?? trailingStatus }
    /// Compact rows under a badge style (`SidebarRowBadgeStyle`): the dim time since the last
    /// change on the right, unless the second line shows the last activity already.
    public var badgeTime: String?
    /// The status block under the name (classic's): the reported entries
    /// with `agentStatus` on, the log line with `log` on and the progress
    /// label with `progress` on. Nil when none of those is reported, so a
    /// quiet workspace keeps its one-line row.
    public var status: SidebarWorkspaceStatus?
    /// The computer the workspace runs on, while the sidebar lists more than one (SidebarMachineMark).
    public var machine: SidebarMachineMark?
    /// The computer as a one-list row names it, with its status when it cannot connect
    /// (`gpu-box · Failed to start`, `SidebarLayout.machineLabel`; set by `SidebarLayoutOptions.rowContent`
    /// in every row mode): no line draws it any more (Leo 2026-10-30), so the row's accessibility label
    /// says it, whether or not the row draws a machine mark. Nil for this Mac and a grouped sidebar.
    public var machineLabel: String?
    /// An expanded row's third line (`meta`) starts with ``machineLabel``, so the row's accessibility label, which
    /// reads that line, does not say the computer again.
    var metaNamesMachine = false
    /// The session tree (`sidebar.sessionTree`): 1 under the workspace whose agent started this one's.
    public var treeDepth = 0
    /// The session tree: the parent's title, when this row's own title is the same name. The row reads
    /// "Subagent of <parent>" instead of its parent's name again (Leo 2026-10-30: "the sidebar tab shouldn't
    /// just be named claude sr2 coord if you can just say it's Subagent of sr2 coord").
    public var subagentOf: String?
    /// The session tree: the Command-number that goes to the row (1 to 9), drawn as a keycap.
    public var keycap: Int?
    /// The session tree: the row's pull requests, a glyph and a count in their status color.
    public var pullRequests: SidebarPullRequestBadge?
    /// The session tree: a parent's chevron (nil without children).
    public var treeFold: SidebarTreeFold?
    /// The session tree: a folded parent's descendants by state, drawn as chips.
    public var rollUp: SidebarTreeRollUp?
    /// Failed subagents of its chats: counted in the title line's failed chip (`SidebarTreeRollUpView`), the row's
    /// one failed mark.
    public var subagentsFailed = 0
    /// What the title line's roll-up draws: the tree's hidden sessions with the failed subagents added to its failed
    /// count, so a failed session or subagent reads as one mark; nil with neither.
    public var drawnRollUp: SidebarTreeRollUp? {
        guard subagentsFailed > 0 else { return rollUp }
        var drawn = rollUp ?? SidebarTreeRollUp()
        drawn.failed += subagentsFailed
        return drawn
    }
    /// The Priority view's chip (`SidebarWorkspace.agentChip`) when it asks for something
    /// (`rowChip`), for the row's accessibility label. Never drawn: a row shows no status words
    /// (Leo 2026-10-21); needs you is the badge's yellow dot.
    public var chip: SidebarPriorityEntry.State?
    /// What the working agent does now (`SidebarWorkspace.agentStep`), in place of the second
    /// line's text: the row view draws it as "Now: …". Set only on a row that has a second line.
    public var now: String?

    public init(icon: WorkspaceIcon? = nil, detail: String? = nil, tabCount: Int? = nil, badge: String? = nil,
                activity: StatusIndicatorState = .idle, progress: SidebarProgress? = nil, showsWorking: Bool = false,
                status: SidebarWorkspaceStatus? = nil) {
        self.icon = icon
        self.detail = detail
        self.tabCount = tabCount
        self.badge = badge
        self.activity = activity
        self.progress = progress
        self.showsWorking = showsWorking
        self.status = status
    }

    /// Separates second-line items.
    public static let separator = " · "

    /// The content of `ws`'s row under `preferences`; `now` decides whether
    /// the last activity shows a time (today) or a date. The second line holds
    /// only the elements the person turned on (`sidebar.workspaceRow`, none by
    /// default): no line of its own repeating the computer, its folder, a Cloud
    /// stage or the description (Leo 2026-10-30, of "local · claude-sr2-coord":
    /// "remove the second line"). The computer stays in the row's machine mark,
    /// its hover card and its accessibility label; the description in its hover
    /// card; an expanded row (`init(expanded:...)`) keeps its own meta line.
    init(_ ws: SidebarWorkspace, preferences: WorkspaceRowPreferences, now: Date = Date(), machine: String? = nil, ages: AgeTextCache,
         relative: Bool = false) {
        self.init(ws, preferences: preferences, now: now, machine: machine, ageCache: ages, relative: relative)
    }

    public init(_ ws: SidebarWorkspace, preferences: WorkspaceRowPreferences, now: Date = Date(), machine: String? = nil) {
        self.init(ws, preferences: preferences, now: now, machine: machine, ageCache: AgeTextCache(), relative: false)
    }

    private init(_ ws: SidebarWorkspace, preferences: WorkspaceRowPreferences, now: Date, machine: String?, ageCache ages: AgeTextCache,
                 relative: Bool) {
        if let layout = preferences.layouts.layout(for: ws.rowKind, agent: ws.kindBrand) {
            self.init(ws, layout: layout, now: now)
            return
        }
        // Rust (`sidebar_row_content::row::row`) picks what the row shows; Swift fills in the values it names.
        let set = preferences.resolved(for: ws.rowKind)
        let last = set.secondLine.contains(.lastActivity) ? ws.rowAge.map { Self.activityText($0, now: now) } : nil
        let request = RowWire(facts: RowFactsWire(ws, lastActivity: last, chatStatus: true),
                              shown: WorkspaceRowElement.allCases.filter(set.shows).map(\.rawValue),
                              second_line: set.secondLine.map(\.rawValue))
        let row = RowContentFFI.call(request, as: RowWire.Reply.self)
        let status = row?.status.flatMap { block in
            ws.reported.map { SidebarWorkspaceStatus(entries: block.entries ? $0.entries : [], log: block.log ? $0.log : nil,
                                                     progressLabel: block.progress_label ? $0.progressLabel : nil) }
        }
        self.init(
            // Task status is already represented by the trailing status dots; only a user icon
            // belongs before the title (Chrome's chat list has no extra idle/status ring).
            icon: row?.icon == true ? ws.icon : nil,
            detail: row?.detail,
            tabCount: row?.tab_count == true ? ws.tabs.count : nil,
            badge: row?.badge,
            activity: row?.activity.value ?? .idle,
            progress: row?.progress == true ? ws.progress : nil,
            showsWorking: row?.shows_working ?? false,
            status: status
        )
        trailingStatus = row?.trailing_status
        badgeTime = row?.badge_time == true ? ws.rowAge.map { Self.ageText($0, now: now, ages: ages, relative: relative) } : nil
    }

    /// An expanded row (`sidebar.density`, cx-13w3; T3 Code / Codex
    /// style): the user's icon only (no kind glyph, WORKSPACE-ROWS-NO-DEFAULT-ICON), a dim second line
    /// (an unread notification's text when `sidebar.workspaceRow.notification` shows it, else the agent chat's last message, else the agent's status line, else
    /// the folder and branch), the time
    /// since the last change on the title's line, and a third line for the
    /// computer and the pull request. `now` is the start of today, so the
    /// time reads in days; a change today shows its time.
    public init(expanded ws: SidebarWorkspace, now: Date, machine: String? = nil, showsNotification: Bool = true,
                showsPullRequest: Bool = true) {
        self.init(expanded: ws, now: now, machine: machine, showsNotification: showsNotification,
                  showsPullRequest: showsPullRequest, ages: AgeTextCache())
    }

    init(expanded ws: SidebarWorkspace, now: Date, machine: String?, showsNotification: Bool, showsPullRequest: Bool,
         ages: AgeTextCache, relative: Bool = false) {
        let reply = Self.expanded(ws, machine: machine, showsNotification: showsNotification, showsPullRequest: showsPullRequest)
        self.init(icon: ws.icon, detail: reply?.detail, activity: reply?.activity.value ?? .idle,
                  progress: reply?.progress == true ? ws.progress : nil, showsWorking: ws.agentWorking)
        expanded = true
        time = ws.rowAge.map { Self.ageText($0, now: now, ages: ages, relative: relative) }
        meta = reply?.meta
        metaNamesMachine = meta != nil && machine?.isEmpty == false
    }

    /// The age of a change, short: a time today, else days (`3d`), weeks
    /// (`3w`) or months (`5mo`), as T3 Code and Codex label chats.
    /// `relative` (`sidebar.relativeTimestamps`): a change under a day old reads as its age from
    /// `now` (`1m` at least, `5m`, `2h`) instead of its time.
    private static let makeRelativeAgeFormatter: @Sendable () -> DateComponentsFormatter = {
        let f = DateComponentsFormatter(); f.unitsStyle = .abbreviated; return f
    }
    private static let makeDayAgeFormatter: @Sendable () -> DateComponentsFormatter = {
        let f = DateComponentsFormatter(); f.unitsStyle = .abbreviated; f.maximumUnitCount = 1
        f.allowedUnits = [.day, .weekOfMonth, .month]; return f
    }

    static func ageText(_ date: Date, now: Date, calendar: Calendar = .current, ages: AgeTextCache = AgeTextCache(),
                        relative: Bool = false) -> String {
        if relative, case let elapsed = now.timeIntervalSince(date), elapsed < 86_400 {
            // Whole minutes, at least one (a change this minute reads `1m`, never `0m`), then whole hours.
            let minutes = max(1, Int(elapsed / 60))
            let shown = minutes < 60 ? minutes : minutes / 60 * 60
            return ages.label(elapsedMinutes: shown, locale: .current) {
                let dict = Thread.current.threadDictionary, key = "cmux.WorkspaceRowContent.relativeAge"
                let formatter = (dict[key] as? DateComponentsFormatter) ?? { let f = makeRelativeAgeFormatter(); dict[key] = f; return f }()
                let units: NSCalendar.Unit = shown < 60 ? [.minute] : [.hour]
                if formatter.allowedUnits != units { formatter.allowedUnits = units }
                return formatter.string(from: TimeInterval(shown) * 60) ?? ""
            }
        }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        let minute = Int(date.timeIntervalSince1970 / 60)
        return ages.label(days: days <= 0 ? nil : days, minute: minute, locale: .current, timeZone: calendar.timeZone) {
            if days <= 0 { return date.formatted(date: .omitted, time: .shortened) }
            // One unit, from whole days, like All chats' ages (`SidebarChatsDesign.age`): no timer.
            let dict = Thread.current.threadDictionary, key = "cmux.WorkspaceRowContent.dayAge"
            let formatter = (dict[key] as? DateComponentsFormatter) ?? { let f = makeDayAgeFormatter(); dict[key] = f; return f }()
            return formatter.string(from: TimeInterval(days) * 86_400) ?? ""
        }
    }

    /// The chip a row may draw: what asks for the user (needs you, failed, lost, Red CI). A finished
    /// chat says nothing in words (Leo 2026-10-21, "WHO BROUGHT BACK THE DONE AND THE TIMERS"): its
    /// unread dot is the cue. Working and idle never reach a row (`SidebarLaneStatus.chip`).
    /// `memo` (`SidebarLayoutOptions.rowChips`): the rule's answer per state name, asked of Rust once and kept, so a
    /// layout of every row asks at most once per state (eight), not once per listed row; nil asks every time.
    static func rowChip(_ state: SidebarPriorityEntry.State?, memo: RustReplyCache<String?, Bool>? = nil) -> SidebarPriorityEntry.State? {
        struct Request: Encodable { let op = "row_chip"; var state: String? }
        struct Answer: Decodable { var state: String? }
        let name: String? = switch state {
        case .needsYou?: "needsYou"
        case .failed?: "failed"
        case .lost?: "lost"
        case .ciFailing?: "ciFailing"
        case .done?: "done"
        case .working?: "working"
        case .idle?: "idle"
        case nil: nil
        }
        guard let memo else { return RowContentFFI.call(Request(state: name), as: Answer.self)?.state == nil ? nil : state }
        // A failed call is not kept (and draws no chip, as without the memo).
        let shows = memo.reply(name) { RowContentFFI.call(Request(state: name), as: Answer.self).map { $0.state != nil } }
        return shows == true ? state : nil
    }

    /// A time today, else a short date: a fixed label needs no timer.
    static func activityText(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        calendar.isDate(date, inSameDayAs: now)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.month(.abbreviated).day())
    }

    /// The progress a row draws as a bar: a value or an error. A connecting
    /// placeholder keeps its dimmed indeterminate bar (its only sign of life).
    static func bar(_ ws: SidebarWorkspace) -> SidebarProgress? {
        expanded(ws, machine: nil, showsNotification: false, showsPullRequest: false)?.progress == true ? ws.progress : nil
    }

    /// The description's first non-empty line, trimmed: what a row shows of it.
    static func descriptionLine(_ ws: SidebarWorkspace) -> String? {
        struct Request: Encodable { let op = "description_line"; var description: String? }
        struct Answer: Decodable { var line: String? }
        guard ws.workspaceDescription != nil else { return nil }
        return RowContentFFI.call(Request(description: ws.workspaceDescription), as: Answer.self)?.line
    }

    /// Drops the agent-session row's synthetic local/session label when it repeats the title.
    /// Other hosts and facts remain visible; the decision is based on the rendered data.
    static func nonRedundantDetail(_ detail: String?, title: String) -> String? {
        struct Request: Encodable { let op = "detail"; var detail: String?, title: String }
        struct Answer: Decodable { var detail: String? }
        guard let detail = nonEmpty(detail) else { return nil }
        return RowContentFFI.call(Request(detail: detail, title: title), as: Answer.self).map(\.detail) ?? detail
    }

    static func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text
    }
}

nonisolated extension WorkspaceRowContent {
    /// Two titles name the same thing: equal once trimmed, ignoring case and diacritics; an empty title names nothing.
    static func sameTitle(_ a: String, _ b: String) -> Bool {
        struct Request: Encodable { let op = "same_title"; var a, b: String }
        struct Answer: Decodable { var same: Bool }
        return RowContentFFI.call(Request(a: a, b: b), as: Answer.self)?.same ?? false
    }

    private struct RowWire: Encodable {
        struct Block: Decodable { var entries, log, progress_label: Bool }
        struct Reply: Decodable {
            var icon: Bool, detail: String?, tab_count: Bool, badge: String?, activity: RowStateWire, progress: Bool
            var shows_working: Bool, status: Block?, trailing_status: String?, badge_time: Bool
        }
        let op = "row"
        var facts: RowFactsWire, shown: [String], second_line: [String]
    }

    private struct ExpandedWire: Encodable {
        struct Reply: Decodable { var detail, meta: String?, activity: RowStateWire, progress: Bool }
        let op = "expanded"
        var facts: RowFactsWire, machine: String?, shows_notification, shows_pull_request: Bool
    }

    private static func expanded(_ ws: SidebarWorkspace, machine: String?, showsNotification: Bool,
                                 showsPullRequest: Bool) -> ExpandedWire.Reply? {
        let request = ExpandedWire(facts: RowFactsWire(ws), machine: machine, shows_notification: showsNotification,
                                   shows_pull_request: showsPullRequest)
        return RowContentFFI.call(request, as: ExpandedWire.Reply.self)
    }
}
