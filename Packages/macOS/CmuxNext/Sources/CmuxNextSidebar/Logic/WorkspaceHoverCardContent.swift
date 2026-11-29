import CmuxNextDesign
import CmuxNextIcons
import CmuxNextResources
import Foundation

/// What the workspace hover card says (Leo 2026-10-08, Codex parity): a
/// title row (the name, a kind or host icon, the relative age) and one row
/// per meaningful fact, each with an icon: the repository and branch (or the folder), pull
/// request, computer, the agent working there (cx-13w3), and each reported status entry with its
/// own icon (cx-qno.11.1), then the preview line (`Preview`). CPU and memory show as one line,
/// and only when notable.
///
/// Leo 2026-10-21 ("this doesn't line up nor work very well"): a home folder is no fact (its
/// "leoli" line was noise), and the preview line says where the workspace stands (it needs you,
/// or its pull request's state in the icon's color) before it falls back to the raw last reply.
struct WorkspaceHoverCardContent: Equatable {
    struct Fact: Equatable {
        var icon: IconName
        var text: String
        /// A status entry's own icon (an SF Symbol name or one emoji), drawn instead of `icon`.
        var mark: String?
        /// A status entry's stored image or SVG, drawn instead of both.
        var image: SidebarFavicon?
        /// A running fact's start: the card appends how long it has run, live.
        var since: Date?
        /// How many lines the text may wrap to (a task or a waiting reason reads in full).
        var lines: Int = 1
        /// The field it shows (`SidebarCardFacts.Fact.kind`), for a custom card.
        var kind = "status"
        /// A colored word ahead of the text (a pull request's "Merged" or "Conflict").
        var status: String?
        var statusTone: HoverCardTone = .secondary
        /// A pull request's added and removed lines.
        var additions: Int?
        var deletions: Int?
        /// The trailing mark: a machine's online dot, a context ring.
        var accessory: HoverCardAccessory?
        /// The text's own ink, over the message or metadata ink (an offline machine's warning).
        var ink: HoverCardTone?
        /// The icon's own ink (a pull request's state, a wait); nil is the metadata ink.
        var iconTone: HoverCardTone?
        /// The card's preview line (`Preview`): the last row, a step apart from the metadata.
        var isPreview = false
        /// The machine a machine row names: its icon draws that machine's color pick, if any.
        var machine: String?
        /// What a click on the row opens in a browser tab of the workspace (a port link's "http://localhost:5173/").
        var link: String?

        /// The row the shared hover card row draws (`HoverCardRowView`).
        var row: HoverCardRowContent {
            HoverCardRowContent(text: text, ink: ink ?? (isMessage ? .primary : .secondary), lines: lines, status: status,
                                statusTone: statusTone, additions: additions, deletions: deletions, accessory: accessory,
                                iconTone: iconTone, iconMachine: machine)
        }

        /// What someone said or asked (a waiting reason, a notification, the task, the last
        /// reply): it reads in the primary ink. Every other row is metadata in the secondary ink,
        /// under the title (Claude desktop's session card: a title, muted metadata, the message).
        var isMessage: Bool { Self.messageKinds.contains(kind) }
        static let messageKinds: Set<String> = ["needsInput", "notification", "task", "description", lastReplyKind]
        /// The agent chat's last reply, the card's last line.
        static let lastReplyKind = "lastReply"
    }

    var title: String
    var icon: IconName
    /// How long ago the workspace was last active ("4w"); nil without activity.
    var age: String?
    var facts: [Fact]
    /// Cloud/remote identity stays visible above the optional details; local has none.
    var host: Fact? = nil
    /// The workspace's merged status and its style hint (the row's indicator).
    var activity: StatusIndicatorState = .idle
    var activityStyle: StatusIndicatorStyle?
    /// When that status began; the status row appends how long it has held, live (cx-swovq).
    var activitySince: Date?
    /// The history lines the card lists, newest first (u3320), filtered by the options.
    var timeline: [SidebarTimelineEntry] = []
    /// The stats line under the status ("Prompts: 4 · Worked 12m"); nil when hidden or empty.
    var stats: String?
    /// The options the card was made with (its layout picks the card's width and history height).
    var options = WorkspaceHoverCardOptions()
    /// The ports the workspace's terminals serve, one row each ("localhost:5173", `WorkspacePortLinks`): shown under
    /// the tab list with details open or not, so a port opens with one click on the card. A workspace on another
    /// machine opens the same address; its browser tab reaches that machine's localhost through the Remote carrier.
    var ports: [Fact] = []
    /// The `ports` entry the port rows come from, for the user's card (`cardFacts`).
    var portsText: String?

    /// The card for `workspace` with the default options and no history (the classic card's facts).
    static func make(_ workspace: SidebarWorkspace, machine: SidebarMachine?, now: Date,
                     pullRequests: SidebarPullRequestBadge? = nil, home: String = NSHomeDirectory()) -> Self {
        make(workspace, machine: machine, now: now, options: { var o = WorkspaceHoverCardOptions(); o.layout = .classic; return o }(),
             timeline: [], pullRequests: pullRequests, home: home)
    }

    /// The card for `workspace` as `options` lay it out (u3320), with its `timeline` (newest first).
    /// `looked`: when the person last looked at it (`SidebarLookedStore`), for the line that says
    /// what its agents did since. `pullRequests`: the row's pull request badge
    /// (`SidebarSessionTree.pullRequests`), for the repository and the state; `home`: this Mac's
    /// home folder, which is no fact.
    ///
    /// Which facts show and in which order, the layout's cut, the history and its stats are the Rust rules'
    /// (`sidebar_hover_card_rules`, `RustSidebarHoverCard`); this rebuilds each fact's icon and words from its kind.
    static func make(_ workspace: SidebarWorkspace, machine: SidebarMachine?, now: Date,
                     options: WorkspaceHoverCardOptions, timeline: [SidebarTimelineEntry], looked: Date? = nil,
                     pullRequests: SidebarPullRequestBadge? = nil, home: String = NSHomeDirectory(),
                     portLinks: (String) -> [WorkspacePortLinks.Link]? = { WorkspacePortLinks().links($0) }) -> Self {
        let remote = machine.flatMap { $0.kind == .local ? nil : $0 }
        let source = Source(workspace: workspace, remote: remote, badge: pullRequests, timed: options.showsTimings,
                            work: WorkspaceHoverCardWork.facts(workspace.detail),
                            origin: WorkspaceHoverCardOrigin.facts(workspace.detail, style: WorkspaceHoverCardOrigin.shipped, title: workspace.title))
        let ports = workspace.ports.flatMap { $0.isEmpty ? nil : $0 }
        let links = options.showsPorts ? ports.flatMap(portLinks) : nil
        var card = WorkspaceHoverCardContent(
            title: workspace.title, icon: remote.map(hostIcon) ?? workspace.kind.iconName,
            age: workspace.lastActivity.flatMap { age(since: $0, now: now) }, facts: [],
            activity: workspace.activity, activityStyle: workspace.activityStyle)
        card.options = options
        let request = RustSidebarHoverCard.CardRequest(
            workspace: rustWorkspace(workspace, work: source.work, origin: source.origin), machine: machine.map(RustSidebarHoverCard.Machine.init),
            now: now.timeIntervalSince1970, options: .init(options), timeline: timeline.map(RustSidebarHoverCard.Entry.init),
            pull_requests: RustSidebarHoverCard.PullRequest.list(pullRequests), home: home, since_looked: looked.flatMap { sinceLooked(timeline, after: $0) },
            port_links: links?.count)
        guard let reply = RustSidebarHoverCard.card(request) else { return card }
        card.facts = reply.facts.compactMap(source.fact)
        if reply.host, let remote {
            card.host = card.facts.first { $0.kind == "machine" } ?? source.machineFact(remote, tone: connectionTone(remote.status))
        }
        card.activitySince = reply.activity_since ? workspace.detail.activitySince : nil
        card.timeline = reply.timeline.compactMap { listing in
            guard timeline.indices.contains(listing.index) else { return nil }
            var entry = timeline[listing.index]
            entry.text = listing.text
            return entry
        }
        card.stats = reply.stats.map {
            Strings.timelineStats(prompts: $0.prompts, worked: $0.worked >= 1 ? elapsed(since: now.addingTimeInterval(-$0.worked), now: now) : nil)
        }
        card.ports = reply.ports.compactMap { row in
            row.index.flatMap { links?.indices.contains($0) == true ? links?[$0] : nil }
                .map { Fact(icon: .network, text: $0.label, kind: "ports", link: $0.url) }
        }
        card.portsText = reply.ports_text ? ports : nil
        return card
    }

    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        return formatter
    }()

    /// A history line's time: the clock time today ("2:03 PM"), else the day ("Oct 18").
    static func timelineTime(_ date: Date, now: Date) -> String {
        Calendar.current.isDate(date, inSameDayAs: now) ? clockFormatter.string(from: date) : dayFormatter.string(from: date)
    }

    /// What the row's agent chat carries per call and spent in the last 24 hours ("312K context ·
    /// $1,421 in 24h"), with the context's share of its window as a ring; nil when acpmux reported
    /// neither (Leo 2026-10-30: "that visibility into huge-blue guys was (and is?) pretty bad").
    static func usageFact(_ detail: SidebarWorkspaceDetail) -> Fact? {
        let context = detail.contextTokens.map { Strings.usageContext($0.formatted(.number.notation(.compactName))) }
        let cost = detail.costUsd24h.map {
            // Half away from zero, as the page's Intl rounds it ($1,420.50 is $1,421 in both).
            Strings.usageCost($0.formatted(.currency(code: "USD").precision(.fractionLength($0 >= 100 ? 0 : 2))
                .rounded(rule: .toNearestOrAwayFromZero)))
        }
        let parts = [context, cost].compactMap { $0 }
        guard !parts.isEmpty else { return nil }
        let share = detail.contextTokens.flatMap { tokens in detail.contextWindow.map { min(1, Double(tokens) / Double($0)) } }
        return Fact(icon: .contextUsage, text: parts.joined(separator: " · "), kind: "usage",
                    accessory: share.map { .ring($0, tone: .secondary) })
    }

    /// The workspace as the Rust rules read it, with the words they pass through (the usage line, the agent's former
    /// name, each presence line) already said here.
    static func rustWorkspace(_ workspace: SidebarWorkspace, work: [Fact], origin: [Fact]) -> RustSidebarHoverCard.Workspace {
        let detail = workspace.detail
        let unread = if case let .count(n) = workspace.unread { n } else { 0 }
        let listed = { (fact: Fact) in RustSidebarHoverCard.Listed(kind: fact.kind, text: fact.text) }
        return RustSidebarHoverCard.Workspace(
            title: workspace.title, needs_input: detail.needsInput, muted: workspace.muted, description: workspace.workspaceDescription,
            task_status: workspace.taskStatus?.title, notification_text: workspace.notificationText, unread: unread,
            agent_display_name: workspace.agentDisplayName, agent_former_name: workspace.agentFormerName,
            formerly: workspace.agentDisplayName.flatMap { name in workspace.agentFormerName.map { Strings.formerlyKnownAs(name, former: $0) } },
            agent_name: workspace.agentName, model: detail.model, usage: usageFact(detail)?.text, context_tokens: detail.contextTokens,
            context_window: detail.contextWindow, task: detail.task, work: work.map(listed), origin: origin.map(listed),
            origin_footer: WorkspaceHoverCardOrigin.isFooter(WorkspaceHoverCardOrigin.shipped), freed: workspace.tabs.filter(\.isFreed).count,
            presence: workspace.presence.map(Strings.presenceLine), command: detail.command, command_since: detail.commandSince != nil,
            directory: workspace.directory, branch: workspace.branch, pull_request: workspace.pullRequest, ports: workspace.ports,
            last_message: workspace.lastMessage, reported: (workspace.reported?.entries ?? []).map(\.displayText),
            checklist: workspace.checklist.map(\.text), waits_for_person: workspace.activity.waitsForPerson,
            needs_you_chip: workspace.agentChip == .needsYou, activity_since: detail.activitySince != nil,
            last_activity: workspace.lastActivity?.timeIntervalSince1970)
    }

    /// What a card's facts come from: each Rust fact names its source by `kind` and `index`; its icon, marks and
    /// localized words are said here.
    private struct Source {
        var workspace: SidebarWorkspace
        var remote: SidebarMachine?
        var badge: SidebarPullRequestBadge?
        /// Whether running facts say how long they have run (`showsTimings`).
        var timed: Bool
        var work: [Fact]
        var origin: [Fact]

        func fact(_ rule: RustSidebarHoverCard.Fact) -> Fact? {
            let text = rule.text ?? ""
            let count = rule.count ?? 0
            let index = rule.index ?? 0
            let kind = rule.kind
            var fact: Fact
            switch kind {
            case "needsInput": fact = Fact(icon: .statusNeedsinput, text: text, kind: kind, iconTone: .attention)
            case mutedKind: fact = Fact(icon: .notification, text: Strings.notificationsMuted, mark: "bell.slash", kind: kind)
            case "description": fact = Fact(icon: .textDescription, text: text, kind: kind)
            case "taskStatus":
                guard let status = workspace.taskStatus else { return nil }
                fact = Fact(icon: status.iconName, text: text, mark: status.symbol, kind: kind)
            case "notification": fact = Fact(icon: .notification, text: text, kind: kind)
            case "unread": fact = Fact(icon: .notification, text: Strings.unreadCount(count), kind: kind)
            case "agent": fact = Fact(icon: .agentChat, text: text, kind: kind)
            case "usage": return usageFact(workspace.detail)
            case "task": fact = Fact(icon: rule.index == nil ? .textDescription : .composerSend, text: text, kind: kind)
            case "freed": fact = Fact(icon: .actionSnooze, text: Strings.freedTerminals(count), kind: kind)
            case "presence":
                guard workspace.presence.indices.contains(index) else { return nil }
                fact = Fact(icon: toolIcon(workspace.presence[index].activity), text: text, kind: kind)
            case "command": fact = Fact(icon: .terminal, text: text, since: rule.timed == true ? workspace.detail.commandSince : nil, kind: kind)
            case "branch": fact = Fact(icon: .gitBranch, text: text, kind: kind)
            case "folder": fact = Fact(icon: .folder, text: text, kind: kind)
            case "pullRequest":
                fact = Fact(icon: .gitPullrequest, text: text, kind: kind)
                if let at = rule.index, let items = badge?.items, items.indices.contains(at), let tone = rule.tone?.hover {
                    fact.status = Strings.pullRequestState(items[at].state)
                    fact.statusTone = tone
                    fact.iconTone = tone
                    fact.additions = rule.additions
                    fact.deletions = rule.deletions
                }
            case "machine":
                guard let remote else { return nil }
                fact = machineFact(remote, tone: rule.tone?.hover ?? .secondary)
            case "machineStatus":
                guard let remote, let word = word(rule.word, status: remote.status) else { return nil }
                fact = Fact(icon: .statusDisconnected, text: word, kind: kind, ink: rule.tone?.hover)
            case "status":
                let entries = workspace.reported?.entries ?? []
                guard entries.indices.contains(index) else { return nil }
                fact = Fact(icon: .listBulletItem, text: text, mark: entries[index].icon, image: entries[index].image)
            case "more": fact = Fact(icon: .overflowMore, text: Strings.statusMore(count), kind: kind)
            case "checklist":
                guard workspace.checklist.indices.contains(index) else { return nil }
                fact = Fact(icon: .listBulletItem, text: text, mark: workspace.checklist[index].state.symbol, kind: kind)
            case Fact.lastReplyKind: fact = Fact(icon: .agentChatList, text: text, kind: kind)
            case needsYouKind:
                fact = Fact(icon: .statusNeedsinput, text: Strings.priorityNeedsYou, kind: kind, ink: .attention, iconTone: .attention)
            case sinceLookedKind: fact = Fact(icon: .historyRecent, text: text, kind: kind)
            case "ports": fact = Fact(icon: .network, text: text, kind: kind)
            default:
                // A running work or origin line, as its own part of the card made it.
                let own = work.indices.contains(index) && work[index].kind == kind ? work : origin
                guard own.indices.contains(index) else { return nil }
                fact = own[index]
                if !timed { fact.since = nil }
                fact.isPreview = rule.preview == true
                return fact
            }
            fact.lines = rule.lines
            fact.isPreview = rule.preview == true
            return fact
        }

        /// The machine and whether it is reachable, as a dot (Codex's sidebar card).
        func machineFact(_ remote: SidebarMachine, tone: HoverCardTone) -> Fact {
            Fact(icon: hostIcon(remote), text: remote.kind == .cloud ? Strings.hoverCloud : remote.name,
                 mark: remote.kind == .cloud ? nil : machineSymbol(remote) ?? "globe", kind: "machine",
                 accessory: .dot(tone), machine: remote.name)
        }
    }

    /// What the card's last line says (Leo 2026-10-21): the latest meaningful status, and the
    /// agent chat's raw last reply only when there is none.
    enum Preview: Equatable {
        /// The workspace waits on the person: the reason row or the waiting status row says so,
        /// else a "Needs you" line; never the raw last reply.
        case needsYou
        /// Its pull request, in its state's color.
        case pullRequest
        /// No status: the agent chat's last reply, when no task says more.
        case message(String)
        /// Nothing to preview.
        case empty
    }

    /// The workspace's notifications are muted.
    static let mutedKind = "muted"

    /// The fact kind of the preview's "Needs you" line.
    static let needsYouKind = "needsYou"

    /// The preview for `workspace`: a wait first, then a pull request (unless `showsGit` is off),
    /// then the last reply (the Rust rules' `preview`).
    static func preview(_ workspace: SidebarWorkspace, pullRequests: SidebarPullRequestBadge?, showsGit: Bool = true) -> Preview {
        let request = RustSidebarHoverCard.PreviewRequest(workspace: rustWorkspace(workspace, work: [], origin: []),
                                                          pull_requests: RustSidebarHoverCard.PullRequest.list(pullRequests), shows_git: showsGit)
        let reply = RustSidebarClient.call(RustSidebarHoverCard.op, request, as: RustSidebarHoverCard.PreviewReply.self)
        switch reply?.preview {
        case "needs_you": return .needsYou
        case "pull_request": return .pullRequest
        case "message": return reply?.message.map(Preview.message) ?? .empty
        default: return .empty
        }
    }

    /// The card's fields for the user's card (`ctx.card`).
    var cardFacts: SidebarCardFacts {
        SidebarCardFacts(
            title: title, status: Strings.activity(activity), statusSinceMs: activitySince.map { $0.timeIntervalSince1970 * 1000 },
            age: age, facts: facts.map { .init(kind: $0.kind, text: $0.text, sinceMs: $0.since.map { $0.timeIntervalSince1970 * 1000 }) }
                + (portsText.map { [.init(kind: "ports", text: $0, sinceMs: nil)] } ?? []))
    }

    /// The icon of what an agent is doing (`SidebarPresence.Activity`).
    private static func toolIcon(_ activity: SidebarPresence.Activity) -> IconName {
        switch activity {
        case .editing: .toolEdit
        case .reading: .toolRead
        case .running: .toolShell
        case .browsing: .toolWeb
        case .thinking, .computerUse, .waiting: .agentActivity
        }
    }

    private static let elapsedFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 2
        formatter.allowedUnits = [.day, .hour, .minute, .second]
        formatter.zeroFormattingBehavior = .dropAll
        return formatter
    }()

    /// How long since `date`, live on the card: "12s", "4m 12s", "1h 3m"; at least one second,
    /// also for a start ahead of this clock (another machine's daemon).
    static func elapsed(since date: Date, now: Date) -> String {
        elapsedFormatter.string(from: max(1, now.timeIntervalSince(date).rounded(.down))) ?? ""
    }

    /// `text · 4m 12s` for a running fact, else `text`.
    static func withElapsed(_ text: String, since: Date?, now: Date) -> String {
        guard let since else { return text }
        return text + " · " + elapsed(since: since, now: now)
    }

    /// The one resource line, or nil before the first sample. Resources are sampled only behind
    /// Show details, so a quiet workspace says so too (Leo 2026-11-22: "some of this is info that
    /// you can fit right in the details area, chief among them the ram and cpu used by a given thing").
    static func resourceLine(_ report: ResourceReport?) -> String? {
        report.map { ResourceFormat.line($0.total) }
    }

    /// The resource row: CPU and memory with the last seconds of CPU as bars, warm when hot
    /// (Leo 2026-10-19: "the CPU related stuff, I think people want to know"); muted while the
    /// workspace is quiet, nil before the first sample. `history` is the CPU of each sample since the card showed, newest last.
    static func resourceRow(_ report: ResourceReport?, history: [Double]) -> HoverCardRowContent? {
        guard let line = resourceLine(report), let total = report?.total else { return nil }
        let cpu = total.cpu ?? 0
        let tone: HoverCardTone = cpu >= 2 ? .danger : cpu >= 1 ? .attention : .secondary
        // Each bar against the busiest sample, at least one core, so a quiet second reads low.
        let peak = max(1, history.max() ?? 0)
        let bars = history.isEmpty ? nil : HoverCardAccessory.bars(history.map { $0 / peak }, tone: tone)
        return HoverCardRowContent(text: line, ink: tone == .secondary ? .secondary : tone, accessory: bars)
    }

    private static func connection(_ status: SidebarMachine.Status) -> RustSidebarHoverCard.ConnectionReply? {
        RustSidebarClient.call(RustSidebarHoverCard.op, RustSidebarHoverCard.ConnectionRequest(status: RustSidebarHoverCard.snake(status.rawValue)),
                               as: RustSidebarHoverCard.ConnectionReply.self)
    }

    /// A machine's link as a color: green connected, yellow on its way, red when it cannot connect,
    /// grey when paused (it resumes on attach).
    static func connectionTone(_ status: SidebarMachine.Status) -> HoverCardTone {
        connection(status)?.tone.hover ?? .secondary
    }

    /// What a machine that is not plainly connected is doing, nil when connected.
    static func connectionWord(_ status: SidebarMachine.Status) -> String? {
        word(connection(status)?.word, status: status)
    }

    /// The rules' word for a machine's link, said.
    private static func word(_ word: String?, status: SidebarMachine.Status) -> String? {
        switch word {
        case "offline": Strings.statusOffline
        case "installing": Strings.statusInstalling
        case "attention": Strings.attentionStatus(status)
        default: nil
        }
    }

    /// The folder worth a line: its own name, or nil for none, `~`, `home` (this Mac's home
    /// folder), a remote machine's home (`/home/<user>`, `/Users/<user>`, `/root`) or `/`. A
    /// workspace that never left home says nothing by naming the user (Leo 2026-10-21). Any
    /// `/Users/<name>` counts, `/Users/Shared` too: a folder one level under `/Users` is a home.
    static func meaningfulFolder(_ directory: String?, home: String = NSHomeDirectory()) -> String? {
        RustSidebarClient.call(RustSidebarHoverCard.op, RustSidebarHoverCard.FolderRequest(directory: directory, home: home),
                               as: RustSidebarHoverCard.FolderReply.self)?.folder
    }
    /// The pull request the card names: the newest open or merged one, else the newest.
    static func newestPullRequest(_ badge: SidebarPullRequestBadge?) -> SidebarPullRequestItem? {
        guard let items = badge?.items else { return nil }
        return items.first { $0.state != .closed } ?? items.first
    }

    /// The SF Symbol a machine's header draws when it has one (its own icon, else the device kind its daemon
    /// reported; `MachineRegistry.withMachineIcons`), so the card's machine line matches the sidebar header.
    private static func machineSymbol(_ machine: SidebarMachine) -> String? {
        if case .symbol(let name, _)? = machine.icon { return name }
        return nil
    }

    /// The title's existing kind glyph; the remote identity row uses a globe.
    private static func hostIcon(_ machine: SidebarMachine) -> IconName {
        switch machine.kind {
        case .local: .machineLocal
        case .cloud: .cloud
        case .ssh, .server: .machineRemote
        }
    }

    private static let ageFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 1
        formatter.allowedUnits = [.weekOfMonth, .day, .hour, .minute]
        return formatter
    }()

    /// "4w", "3d", "5h", "12m"; nil under a minute.
    static func age(since date: Date, now: Date) -> String? {
        let seconds = now.timeIntervalSince(date)
        guard seconds >= 60 else { return nil }
        return ageFormatter.string(from: seconds)
    }
}

private extension StatusIndicatorState {
    /// Waiting for the person (its status row says so).
    var waitsForPerson: Bool {
        if case .waiting = self { return true }
        return false
    }
}
