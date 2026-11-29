#if DEBUG
public import AppKit
import CmuxNextDesign
import CmuxNextIcons
import CmuxNextResources

/// DEBUG ONLY: the workspace hover card in each of its kinds over fixture data, for the hover card
/// gallery (`debug.hover_cards {gallery}`, HoverCardGallery, the macOS tour's `hover-card` shots; Leo 2026-10-19, the
/// Codex sidebar card and Claude desktop's PR list). The words are fixture data, like a mock's.
public struct WorkspaceHoverCardGallery {
    public init() {}
    /// Each state's name and its card on the overlay glass, configured; resources sampled a few
    /// times so the CPU bars show.
    @MainActor public static func cards(now: Date = Date()) -> [(name: String, view: NSView)] {
        let mixedTabs = [
                SidebarTab(id: TabID("terminal"), title: "app", kind: .terminal, folder: "~", state: .success),
                SidebarTab(id: TabID("claude"), title: "Claude Code", kind: .agentChat, folder: "~/Projects/cmux", state: .working),
                SidebarTab(id: TabID("review"), title: "Review changes", kind: .conversation, folder: "~/Projects/cmux", state: .waiting),
        ]
        typealias Fact = WorkspaceHoverCardContent.Fact
        let agent = Fact(icon: .agentChat, text: "Codex · gpt-6.1-sol", kind: "agent")
        let folder = Fact(icon: .folder, text: "docs", kind: "folder")
        // The repository and branch on one line (Leo 2026-10-21); a home folder is no line at all.
        let branch = Fact(icon: .gitBranch, text: "cmux · feat/shared-hover-card", kind: "branch")
        let reply = Fact(icon: .agentChatList, text: "Done: the tab and session cards share one row now, with the PR status in color.",
                         lines: 2, kind: Fact.lastReplyKind, isPreview: true)
        // What the agent chat carries per call and spent in 24 hours (acpmux `usageStats`).
        let usage = Fact(icon: .contextUsage, text: "312K context · $1,421 in 24h", kind: "usage", accessory: .ring(0.31, tone: .secondary))
        // A pull request as the card's preview: its state in color, the icon in that color too.
        func pr(_ status: String, _ tone: HoverCardTone, adds: Int, dels: Int, preview: Bool = true) -> Fact {
            Fact(icon: .gitPullrequest, text: "#22231 Share one hover card row", kind: "pullRequest", status: status, statusTone: tone,
                 additions: adds, deletions: dels, iconTone: tone, isPreview: preview)
        }
        // A made-up machine name: the capture's privacy check refuses a real host's.
        let machine = Fact(icon: .machineRemote, text: "dev-mini", kind: "machine", accessory: .dot(.danger))
        let offline = Fact(icon: .statusDisconnected, text: "Remote environment is offline", kind: "machineStatus", ink: .danger)
        let states: [(String, WorkspaceHoverCardContent, [Double])] = [
            ("Agent running", WorkspaceHoverCardContent(
                title: "Make the hover cards look like Codex's", icon: .agentChat, age: "3m",
                facts: [agent, usage, branch, pr("Checks running", .attention, adds: 412, dels: 96)],
                activity: .working, activitySince: now.addingTimeInterval(-192)), [0.4, 0.9, 1.3, 1.8, 2.2, 1.6, 2.4]),
            ("Agent idle", WorkspaceHoverCardContent(
                title: "Fix the session hover card", icon: .agentChat, age: "1d",
                facts: [agent, branch, reply]), []),
            // A chat that never left the home folder: the name, then the last reply on its icon's line.
            ("Chat at home", WorkspaceHoverCardContent(
                title: "web-ota", icon: .agentChat, age: "2h",
                facts: [reply]), []),
            ("Remote offline", WorkspaceHoverCardContent(
                title: "Deploy the docs", icon: .machineRemote, age: "2h",
                facts: [folder, machine, offline]), []),
            ("PR conflict", WorkspaceHoverCardContent(
                title: "Sidebar rows badge their logo's corner", icon: .agentChat, age: "5h",
                facts: [branch, pr("Conflict", .attention, adds: 88, dels: 31, preview: false),
                        pr("Checks failed", .danger, adds: 88, dels: 31)]), []),
            ("PR merged", WorkspaceHoverCardContent(
                title: "Overlays are themed Liquid Glass", icon: .agentChat, age: "4w",
                facts: [branch, pr("Merged", .merged, adds: 69, dels: 32)]), []),
        ]
        let richCards = states.map { name, content, cpu in
            let card = WorkspaceHoverCardView()
            card.configure(content, now: now)
            card.detailsToggle.performClick(nil)
            for value in cpu {
                card.setResources(ResourceReport(total: ResourceUsage(cpu: value, memoryBytes: 2_300 << 20), processCount: 6))
            }
            return (name, HoverCardGalleryHost(body: card) { [weak card] in card?.applyColors() })
        }
        let content = WorkspaceHoverCardContent(
            title: "Review the sidebar", icon: .agentChat, age: "3m",
            facts: [agent, branch, reply], activity: .working, activitySince: now.addingTimeInterval(-192))
        let overflow = mixedTabs + (1...4).map {
            SidebarTab(id: TabID("docs-\($0)"), title: "Documentation \($0)", kind: .browser, state: .success)
        }
        let variants: [(String, WorkspaceHoverCardView.TabPlacement, Int, Bool, Bool)] = [
            ("Tabs after status · 4 + more", .afterStatus, 4, true, true),
            ("Tabs below title · 3 + more", .afterTitle, 3, true, true),
            ("Tabs below details · 6 compact + more", .afterDetails, 6, false, true),
            ("Tabs first · details collapsed · chosen", .afterTitle, 4, true, false),
        ]
        let tabCards = variants.map { name, placement, limit, details, expanded in
            let card = WorkspaceHoverCardView(tabPlacement: placement, style: WorkspaceTabHoverCardStyle(twoLines: details, rowLimit: limit))
            card.configure(content, now: now)
            card.configureTabs(title: content.title, tabs: overflow, now: now)
            if expanded { card.detailsToggle.performClick(nil) }
            return (name, HoverCardGalleryHost(body: card) { [weak card] in card?.applyColors() })
        }
        return paneShapeCards(now: now) + layoutCards(now: now) + tabCards + tabRowCards(now: now) + [cloudCard(now: now)] + portCards(now: now)
            + closeAndSpinnerCards(now: now) + workCards(now: now) + originCards(now: now) + richCards
    }

    /// A workspace whose terminal serves a dev server (its `ports` entry, ":5173"): one row per port under the tab
    /// list, with details shut or open, that opens the port in a browser tab of the workspace; on another machine the
    /// same row opens that machine's localhost (the header names the machine once). Hovered: the tab rows' fill.
    @MainActor static func portCards(now: Date) -> [(name: String, view: NSView)] {
        // Made-up machine names: the capture's privacy check refuses a real host's.
        let local = SidebarMachine(id: .local, name: "studio", kind: .local)
        let remote = SidebarMachine(id: MachineID("dev-mini"), name: "dev-mini", kind: .ssh, status: .connected)
        var shell = SidebarTab(id: TabID("dev"), title: "~/Projects/web", kind: .terminal, folder: "~/Projects/web")
        shell.command = "npm run dev"
        let states: [(String, SidebarMachine, String, Bool, Bool)] = [
            ("Ports · this Mac · one port", local, ":5173", false, false),
            ("Ports · this Mac · two ports · details open", local, ":3000, :5173", true, false),
            ("Ports · another machine · its localhost", remote, ":5173", false, false),
            ("Ports · port row hovered", local, ":5173", false, true),
        ]
        return states.map { name, machine, ports, expanded, hovered in
            var workspace = SidebarWorkspace(id: WorkspaceID("ports-\(machine.id.rawValue)"), machineID: machine.id, title: "web")
            workspace.tabs = [shell]
            workspace.ports = ports
            let card = WorkspaceHoverCardView()
            card.configure(.make(workspace, machine: machine, now: now), now: now)
            card.configureTabs(title: workspace.title, tabs: workspace.tabs, now: now, machine: machine)
            card.onOpenPort = { _, _ in }
            if expanded { card.detailsToggle.performClick(nil) }
            if hovered { card.portViews.first?.isHovered = true }
            return (name, HoverCardGalleryHost(body: card) { [weak card] in card?.applyColors() })
        }
    }

    /// One workspace with a long history, as the Timeline layout (the default until 2026-11-20) and as
    /// Compact, the default since (Lawrence 2026-11-20: "drastically simplify all parts of the UI"):
    /// both through `WorkspaceHoverCardContent.make(options:)`, the path a hovered row takes.
    @MainActor static func layoutCards(now: Date) -> [(name: String, view: NSView)] {
        var workspace = SidebarWorkspace(id: WorkspaceID("layouts"), machineID: .local, title: "Simplify the UI")
        workspace.tabs = [SidebarTab(id: TabID("chat"), title: "Claude Code", kind: .agentChat, folder: "~/Projects/cmux", state: .success)]
        let moments: [(SidebarTimelineEntry.Kind, TimeInterval, String?)] = [
            (.finished, 60, nil), (.prompt, 420, "Take the before and after shots"), (.finished, 900, nil),
            (.prompt, 1_500, "Make the hover card compact"), (.waiting, 2_100, nil), (.prompt, 2_700, "Cut the tip card"),
            (.finished, 3_300, nil), (.prompt, 3_900, "Hide the sidebar search button"), (.finished, 4_500, nil),
            (.prompt, 5_100, "Map every surface"),
        ]
        let timeline = moments.map { kind, ago, text in
            SidebarTimelineEntry(kind: kind, date: now.addingTimeInterval(-ago), text: text, agent: "Claude Code")
        }
        let local = SidebarMachine(id: .local, name: "studio", kind: .local)
        // Each layout as a hovered row opens it (details folded), then with Show details open: the gallery window
        // takes no clicks, so a capture can only show the history the Compact layout cuts from an open pair.
        let pairs: [(WorkspaceHoverCardOptions.Layout, String, Bool)] = [
            (.timeline, "Layout · Timeline (before 2026-11-20)", false), (.compact, "Layout · Compact · chosen", false),
            (.timeline, "Layout · Timeline · details open", true), (.compact, "Layout · Compact · details open", true),
        ]
        return pairs.map { layout, name, open in
            var options = WorkspaceHoverCardOptions()
            options.layout = layout
            let content = WorkspaceHoverCardContent.make(workspace, machine: local, now: now, options: options, timeline: timeline)
            let card = WorkspaceHoverCardView()
            card.configure(content, now: now)
            card.configureTabs(title: workspace.title, tabs: workspace.tabs, now: now, machine: local)
            if open { card.detailsToggle.performClick(nil) }
            return (name, HoverCardGalleryHost(body: card) { [weak card] in card?.applyColors() })
        }
    }

    /// A Cloud workspace with one terminal (Leo 2026-11-02, on a card that said Cloud four times: "isn't this
    /// extremely stupid looking?" / "the tiny cloud icon the repeated cloud cloud cloud"): the header names the
    /// machine once beside the title, its dot beside it, and the terminal's row does not repeat it.
    @MainActor static func cloudCard(now: Date) -> (name: String, view: NSView) {
        // A made-up machine name: the capture's privacy check refuses a real host's.
        let cloud = SidebarMachine(id: MachineID("cloud-a"), name: "cloud-a", kind: .cloud, status: .connected)
        var workspace = SidebarWorkspace(id: WorkspaceID("cloud-ws"), machineID: cloud.id, title: "workspace-2")
        workspace.tabs = [SidebarTab(id: TabID("terminal"), title: "Terminal", kind: .terminal)]
        let card = WorkspaceHoverCardView()
        card.configure(.make(workspace, machine: cloud, now: now), now: now)
        card.configureTabs(title: workspace.title, tabs: workspace.tabs, now: now, machine: cloud)
        return ("Cloud workspace · machine named once · chosen", HoverCardGalleryHost(body: card) { [weak card] in card?.applyColors() })
    }

    /// Leo 2026-11-02: "YOU SHOULD BE ABLE TO CLOSE THESE TABS FROM THE HOVER PREVIEW" / "PLUS THE PLACEMENT LOOKS
    /// LIKE SHIT". A working lane chat with its subagents and commands: its short session name, the spinner after
    /// the title, a meta line with no "Working"; once at rest and once with its row hovered, showing the ✕.
    @MainActor static func closeAndSpinnerCards(now: Date) -> [(name: String, view: NSView)] {
        var chat = SidebarTab(id: TabID("lane"), title: "lane-vm-11/nightly-rollback", kind: .agentChat, brand: "codex",
                              folder: "~/Projects/cmux", state: .working, lastActivity: now.addingTimeInterval(-120))
        chat.model = "gpt-6.1-sol"
        chat.subagentsRunning = 2
        chat.commandsRunning = 2
        var shell = SidebarTab(id: TabID("shell"), title: "~", kind: .terminal, folder: "~")
        shell.command = "npm test"
        let tabs = [chat, shell, SidebarTab(id: TabID("done"), title: "Review changes", kind: .conversation, folder: "~/Projects/cmux",
                                            state: .success)]
        let local = SidebarMachine(id: .local, name: "studio", kind: .local)
        let content = WorkspaceHoverCardContent(title: "nightly-rollback", icon: .agentChat, facts: [])
        return [("Tab rows · spinner after the title · chosen", false), ("Tab rows · close ✕ on hover · chosen", true)].map { name, hovered in
            let card = WorkspaceHoverCardView()
            card.configure(content, now: now)
            card.configureTabs(title: content.title, tabs: tabs, now: now, machine: local)
            card.tabList.onClose = { _ in }
            if hovered { card.tabList.rowViews.first?.isHovered = true }
            return (name, HoverCardGalleryHost(body: card) { [weak card] in card?.applyColors() })
        }
    }

    /// The tab rows' line in each style (Leo 2026-11-01: "local or nonlocal is probably useful to see in the
    /// hover previews"; "these are not informative enough nor look very good. there's no symbols, not much
    /// metadata, nothing"), on this Mac and on another machine; the shipped one says so in its name. On another
    /// machine the card's header names it, so its rows name none (Leo 2026-11-02: "the repeated cloud cloud cloud").
    @MainActor static func tabRowCards(now: Date) -> [(name: String, view: NSView)] {
        var chat = SidebarTab(id: TabID("coord"), title: "claude-sr2-coord", kind: .agentChat, brand: "claude", folder: "~/Projects",
                              state: .working, lastActivity: now.addingTimeInterval(-60))
        chat.model = "claude-opus-5-5"
        chat.subagentsRunning = 2
        var shell = SidebarTab(id: TabID("shell"), title: "~", kind: .terminal, folder: "~")
        shell.command = "npm test"
        var pull = SidebarTab(id: TabID("pr"), title: "Hover card rows · Pull Request #12", kind: .browser, host: "github.com")
        pull.path = "/manaflow-ai/cmux/pull/12"
        var unloaded = SidebarTab(id: TabID("issues"), title: "github.com", kind: .browser, host: "github.com")
        unloaded.path = "/manaflow-ai/cmux/issues"
        let tabs = [chat, shell, pull, unloaded, SidebarTab(id: TabID("new"), title: Strings.hoverCardNewTab, kind: .newTab)]
        // A made-up machine name: the capture's privacy check refuses a real host's.
        let local = SidebarMachine(id: .local, name: "studio", kind: .local)
        let remote = SidebarMachine(id: MachineID("dev-mini"), name: "dev-mini", kind: .ssh)
        var everyLine = WorkspaceTabHoverCardStyle.standard
        everyLine.namesLocalMachine = true
        var trailing = WorkspaceTabHoverCardStyle.standard
        trailing.trailing = .machine
        var before = WorkspaceTabHoverCardStyle.standard
        before.detail = [.place, .state, .time]
        let variants: [(String, WorkspaceTabHoverCardStyle)] = [
            ("Tab rows · only another machine named · chosen", .standard),
            ("Tab rows · machine on every line", everyLine),
            ("Tab rows · machine in the trailing column", trailing),
            ("Tab rows · before (place · state · time)", before),
        ]
        let content = WorkspaceHoverCardContent(title: "claude-sr2-coord", icon: .agentChat, facts: [])
        return variants.flatMap { name, style in
            [(local, "this Mac"), (remote, "another machine")].map { machine, place in
                let card = WorkspaceHoverCardView(style: style)
                card.configure(content, now: now)
                card.configureTabs(title: content.title, tabs: tabs, now: now, machine: machine)
                return ("\(name) · \(place)", HoverCardGalleryHost(body: card) { [weak card] in card?.applyColors() })
            }
        }
    }

    /// The expanded card with its agent's running work, in each `WorkspaceHoverCardWork.Style`
    /// (Leo 2026-11-01: "this hover preview being able to see the # of associated subagents and
    /// whatnot"); the shipped one says so in its name. Its History holds no inbox notice.
    @MainActor static func workCards(now: Date) -> [(name: String, view: NSView)] {
        var detail = SidebarWorkspaceDetail()
        detail.subagentsRunning = 3
        detail.commandsRunning = 1
        detail.subagentNames = ["Review the hover card", "Fix the sidebar test", "Gallery captures"]
        var chat = SidebarTab(id: TabID("lead"), title: "dev-lane/ui-lead", kind: .agentChat, folder: "~/Projects/cmux", state: .working)
        chat.subagentsRunning = 3
        chat.commandsRunning = 1
        let timeline = [
            SidebarTimelineEntry(kind: .prompt, date: now.addingTimeInterval(-60), text: "Land the hover card change", agent: "Claude Code"),
            SidebarTimelineEntry(kind: .prompt, date: now.addingTimeInterval(-900), text: "Look at the sidebar previews", agent: "Claude Code"),
        ]
        return WorkspaceHoverCardWork.Style.allCases.map { style in
            var content = WorkspaceHoverCardContent(
                title: "UI lead", icon: .agentChat,
                facts: [WorkspaceHoverCardContent.Fact(icon: .agentChat, text: "Claude Code · claude-opus-5-5", kind: "agent")]
                    + WorkspaceHoverCardWork.facts(detail, style: style),
                activity: .working, activitySince: now.addingTimeInterval(-41))
            content.timeline = timeline
            content.stats = Strings.timelineStats(prompts: 2, worked: "26m 52s")
            let card = WorkspaceHoverCardView()
            card.configure(content, now: now)
            card.tabList.configure(title: content.title, tabs: [chat])
            card.detailsToggle.performClick(nil)
            let shipped = style == WorkspaceHoverCardWork.shipped ? " · chosen" : ""
            return ("Running work · \(style.rawValue)\(shipped)", HoverCardGalleryHost(body: card) { [weak card] in card?.applyColors() })
        }
    }

    /// Who made the workspace and why, in each `WorkspaceHoverCardOrigin.Style` (Leo 2026-11-19:
    /// "acpmux should expose these a lot better"): an agent with every field, an agent with no purpose, a
    /// script, and a workspace the person made, which shows nothing new. The shipped style says so in its name.
    @MainActor static func originCards(now: Date) -> [(name: String, view: NSView)] {
        let made = WorkspaceHoverCardOrigin.Style.allCases.flatMap { style in
            originStates.filter { $0.1 != nil }.map { state, origin in
                let shipped = style == WorkspaceHoverCardOrigin.shipped ? " · chosen" : ""
                return card("Origin · \(style.rawValue) · \(state)\(shipped)", originView(origin, style, now: now))
            }
        }
        return made + originStates.filter { $0.1 == nil }.map { state, _ in
            card("Origin · \(state) · nothing new", originView(nil, WorkspaceHoverCardOrigin.shipped, now: now))
        }
    }

    /// The split miniature in each ``WorkspacePaneShapeView/Style`` (Leo 2026-11-27, ask-41ab071a20: "this hover
    /// preview is a bit shit"): a page on the left, a terminal over a chat on the right, each pictured as a screen
    /// of its kind would be (a page's head at its top, a shell's prompt and a chat's latest reply at their bottoms).
    @MainActor static func paneShapeCards(now: Date) -> [(name: String, view: NSView)] {
        let tabs = [
            SidebarTab(id: TabID("shape-page"), title: "Pull request 812", kind: .browser, state: .idle, host: "github.com"),
            SidebarTab(id: TabID("shape-shell"), title: "bun dev", kind: .terminal, folder: "~/Projects/tiny-weather", state: .working),
            SidebarTab(id: TabID("shape-chat"), title: "Forecast widget", kind: .agentChat, folder: "~/Projects/tiny-weather", state: .working),
        ]
        let shape = SidebarPaneShape.split(
            axis: .horizontal, ratio: 0.55,
            .pane(.init(kind: .browser, tab: tabs[0].id)),
            .split(axis: .vertical, ratio: 0.5, .pane(.init(kind: .terminal, tab: tabs[1].id, focused: true)),
                   .pane(.init(kind: .harness, tab: tabs[2].id))))
        let pictures: [(TabID, CGImage?)] = [
            (tabs[0].id, fixtureScreen(dark: false, head: true)), (tabs[1].id, fixtureScreen(dark: true, head: false)),
            (tabs[2].id, fixtureScreen(dark: false, head: false)),
        ]
        let content = WorkspaceHoverCardContent(title: "Forecast widget", icon: .agentChat, age: "4m", facts: [])
        return WorkspacePaneShapeView.Style.variants.map { style in
            let view = WorkspaceHoverCardView()
            for case let (tab, picture?) in pictures { view.paneShape.thumbnails.seed(picture, for: tab) }
            view.paneShape.style = style
            view.configure(content, now: now)
            view.configureTabs(title: content.title, tabs: tabs, now: now)
            view.configurePaneShape(shape, tabs: tabs)
            return card("Pane miniature · \(style.name)", view)
        }
    }

    /// A made-up 1440×900 screen: lines of text grey on its background, a header bar on a page (`head`), the
    /// newest lines at the bottom otherwise (a shell, a chat), so a tile shows which end it keeps.
    static func fixtureScreen(dark: Bool, head: Bool) -> CGImage? {
        let (width, height) = (1440, 900)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.setFillColor(CGColor(gray: dark ? 0.1 : 0.97, alpha: 1)) // colour-allow: a DEBUG gallery fixture's made-up screen pixels, not app chrome
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // CGContext's origin is bottom-left: y = height is the screen's top.
        if head {
            context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1)) // colour-allow: a DEBUG gallery fixture's made-up screen pixels, not app chrome
            context.fill(CGRect(x: 0, y: height - 120, width: width, height: 120))
        }
        context.setFillColor(CGColor(gray: dark ? 0.75 : 0.35, alpha: 1)) // colour-allow: a DEBUG gallery fixture's made-up screen pixels, not app chrome
        let lines = head ? stride(from: height - 180, to: 200, by: -60) : stride(from: 40, to: 460, by: 60)
        for (index, y) in lines.enumerated() {
            context.fill(CGRect(x: 60, y: y, width: [1100, 820, 1240, 640, 980][index % 5], height: 28))
        }
        if !head {
            context.setFillColor(CGColor(red: 0.3, green: 0.8, blue: 0.4, alpha: 1))  // the prompt, the latest reply // colour-allow: a DEBUG gallery fixture's made-up screen pixels, not app chrome
            context.fill(CGRect(x: 60, y: 40, width: 60, height: 28))
        }
        return context.makeImage()
    }

    @MainActor private static func card(_ name: String, _ view: WorkspaceHoverCardView) -> (name: String, view: NSView) {
        (name, HoverCardGalleryHost(body: view) { [weak view] in view?.applyColors() })
    }

    /// The origin gallery's states. Made-up session and machine names: the capture's privacy check refuses a real
    /// host's.
    static let originStates: [(String, SidebarWorkspaceOrigin?)] = [
        ("agent", SidebarWorkspaceOrigin(kind: .agent, sessionName: "desktop-helper", sessionID: "5f2c9a7e-81d4-4b6a-9e1f",
                                         host: "dev-mini", purpose: "Demo project for the weather widget")),
        ("agent, no purpose", SidebarWorkspaceOrigin(kind: .agent, sessionID: "5f2c9a7e-81d4-4b6a-9e1f", host: "dev-mini")),
        ("script", SidebarWorkspaceOrigin(kind: .script, host: "dev-mini", purpose: "Nightly example.com smoke test")),
        ("person", nil),
    ]

    /// The expanded card of a workspace `origin` made, its origin drawn in `style`.
    @MainActor static func originView(_ origin: SidebarWorkspaceOrigin?, _ style: WorkspaceHoverCardOrigin.Style,
                                      now: Date) -> WorkspaceHoverCardView {
        typealias Fact = WorkspaceHoverCardContent.Fact
        let folder = Fact(icon: .folder, text: "tiny-weather", kind: "folder")
        let reply = Fact(icon: .agentChatList, text: "Done: the widget shows the forecast for the next six hours.",
                         lines: 2, kind: Fact.lastReplyKind, isPreview: true)
        var detail = SidebarWorkspaceDetail()
        detail.origin = origin
        let lines = WorkspaceHoverCardOrigin.facts(detail, style: style)
        let facts = WorkspaceHoverCardOrigin.isFooter(style) ? [folder, reply] + lines : [folder] + lines + [reply]
        let content = WorkspaceHoverCardContent(title: "Weather widget", icon: .agentChat, age: "2h", facts: facts)
        let view = WorkspaceHoverCardView()
        view.configure(content, now: now)
        view.detailsToggle.performClick(nil)
        return view
    }

}
#endif
