// DEBUG and Demo builds only: mock content is never compiled into Production.
#if DEBUG
import Foundation

extension AppStore {
    /// Sample data for previews, UI verification and first-run demos.
    public static func mock(now: Date = Date(), tabMemory: TabMemory = .standard, groupFolds: WorkspaceGroupFolds = .inMemory()) -> AppStore {
        // CMUX_MOBILE_DEMO_PLAIN_MACS=1: no person's name, for setup's intro pictures.
        let plain = ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_PLAIN_MACS"] == "1"
        let teams = [
            // Two Macs, one asleep: the Workspaces list's realistic mix.
            Team(id: "team-manaflow", name: "Manaflow", macs: [
                MacDevice(id: "mac-studio", name: plain ? "Mac Studio" : "Aziz's Mac Studio", isOnline: true),
                MacDevice(id: "mbp", name: "MacBook Pro", isOnline: false, lastSeenAt: now.addingTimeInterval(-2 * 3600)),
            ]),
            Team(id: "personal-mock", name: "Personal", appearance: TeamAppearance(colorHex: "#30D158", emoji: "🌵"), macs: [
                MacDevice(id: "mbp-home", name: "Home MacBook", isOnline: false),
                // Two Macs that share a name (a reinstall, or two laptops):
                // the lists tag each with its id ending.
                MacDevice(id: "8c41e0d2-3f2a", name: "Aziz's MacBook Pro", isOnline: true),
                MacDevice(id: "5b97a6f1-91c7", name: "Aziz's MacBook Pro", isOnline: false, lastSeenAt: now.addingTimeInterval(-3 * 86400)),
            ]),
            Team(id: "team-fleet", name: "Build Fleet", macs: (1...8).map {
                MacDevice(id: "mini-\($0)", name: "mini \($0)", isOnline: $0 % 3 != 0)
            }),
        ]
        func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        // Needs you (2), working (2), done (1), idle, then the asleep MacBook Pro's.
        let workspaces = [
            Workspace(
                id: "ws-cmux", macID: "mac-studio", title: "cmux", directory: "~/Development/cmux", branch: "feat-cmux-next-ios",
                tabs: [
                    WorkspaceTab(id: "t-claude", kind: .agent, title: "Claude", subtitle: "Refactor transport layer", harness: "claude",
                                 agentStatus: .waiting),
                    WorkspaceTab(id: "t-zsh", kind: .terminal, title: "zsh", subtitle: "~/Development/cmux"),
                    WorkspaceTab(id: "t-docs", kind: .browser, title: "Swift docs", subtitle: "developer.apple.com",
                                 url: URL(string: "https://developer.apple.com/documentation/swiftui")),
                ],
                lastActivityAt: ago(1), needsAttention: true, hasUnread: true,
                colorHex: "#0A84FF", icon: "terminal"
            ),
            Workspace(
                id: "ws-web", macID: "mac-studio", title: "cmux.com", directory: "~/Development/web", branch: "main",
                tabs: [
                    WorkspaceTab(id: "t-codex", kind: .agent, title: "Codex", subtitle: "Fix pricing page layout", harness: "codex",
                                 agentStatus: .working),
                    WorkspaceTab(id: "t-dev", kind: .terminal, title: "bun dev", subtitle: "localhost:3000"),
                ],
                lastActivityAt: ago(3), isWorking: true, colorHex: "#BF5AF2", icon: "globe"
            ),
            Workspace(
                id: "ws-ios", macID: "mac-studio", title: "cmux-next-ios", directory: "~/Development/cmux/cmux-next-ios", branch: "feat-cmux-next-ios-wsdesign",
                tabs: [
                    WorkspaceTab(id: "t-ios-build", kind: .terminal, title: "xcodebuild", subtitle: "~/Development/cmux/cmux-next-ios"),
                    WorkspaceTab(id: "t-ios-claude", kind: .agent, title: "Claude", subtitle: "Redesign the workspaces list", harness: "claude",
                                 agentStatus: .working),
                ],
                lastActivityAt: ago(6), isWorking: true, colorHex: "#30D158", icon: "iphone", activeTabID: "t-ios-build"
            ),
            Workspace(
                id: "ws-infra", macID: "mac-studio", title: "fleet", directory: "~/fleet", branch: "mini-recovery",
                tabs: [
                    WorkspaceTab(id: "t-fleet-claude", kind: .agent, title: "Claude", subtitle: "Audit runner labels", harness: "claude"),
                    WorkspaceTab(id: "t-htop", kind: .terminal, title: "htop", subtitle: "TUI"),
                ],
                lastActivityAt: ago(12), hasUnread: true, colorHex: "#FF9F0A", icon: "server.rack"
            ),
            // The waiting agent is the second tab: a tap still lands on it.
            Workspace(
                id: "ws-ghostty", macID: "mac-studio", title: "ghostty", directory: "~/Development/ghostty", branch: "sync-upstream",
                tabs: [
                    WorkspaceTab(id: "t-gh-zsh", kind: .terminal, title: "zsh", subtitle: "~/Development/ghostty"),
                    WorkspaceTab(id: "t-gh-codex", kind: .agent, title: "Codex", subtitle: "Resolve merge conflicts", harness: "codex",
                                 agentStatus: .waiting),
                ],
                lastActivityAt: ago(25), needsAttention: true
            ),
            Workspace(
                id: "ws-design", macID: "mac-studio", title: "design system", directory: "~/Development/design", branch: "tokens-v2",
                tabs: [WorkspaceTab(id: "t-design", kind: .terminal, title: "zsh", subtitle: "~/Development/design")],
                lastActivityAt: ago(130)
            ),
            Workspace(
                id: "ws-blog", macID: "mac-studio", title: "blog", directory: "~/Development/blog", branch: "main",
                tabs: [WorkspaceTab(id: "t-blog", kind: .browser, title: "Preview", subtitle: "localhost:4321",
                                    url: URL(string: "http://localhost:4321"))],
                lastActivityAt: ago(26 * 60)
            ),
            Workspace(
                id: "ws-release", macID: "mac-studio", title: "release 0.64", directory: "~/Development/cmux", branch: "release/0.64",
                tabs: [WorkspaceTab(id: "t-release", kind: .terminal, title: "zsh", subtitle: "~/Development/cmux")],
                lastActivityAt: ago(3 * 24 * 60)
            ),
            Workspace(
                id: "ws-zed", macID: "mbp", title: "zed", directory: "~/Development/zed", branch: "cmux-fork",
                tabs: [
                    WorkspaceTab(id: "t-zed-claude", kind: .agent, title: "Claude", subtitle: "Port the tab strip", harness: "claude"),
                    WorkspaceTab(id: "t-zed-cargo", kind: .terminal, title: "cargo build", subtitle: "~/Development/zed"),
                ],
                lastActivityAt: ago(150)
            ),
            Workspace(
                id: "ws-notes", macID: "mbp", title: "notes", directory: "~/notes", branch: "main",
                tabs: [WorkspaceTab(id: "t-notes", kind: .terminal, title: "nvim", subtitle: "~/notes")],
                lastActivityAt: ago(5 * 60)
            ),
            Workspace(
                id: "ws-dotfiles", macID: "mbp", title: "dotfiles", directory: "~/dotfiles", branch: "main",
                tabs: [WorkspaceTab(id: "t-dotfiles", kind: .terminal, title: "nvim", subtitle: "~/dotfiles")],
                lastActivityAt: ago(4 * 24 * 60)
            ),
            // Personal's same-name Macs (3F2A online, 91C7 asleep): the
            // Workspaces list's tagged rows and folded group.
            Workspace(
                id: "ws-site", macID: "8c41e0d2-3f2a", title: "site", directory: "~/Development/site", branch: "main",
                tabs: [WorkspaceTab(id: "t-site", kind: .terminal, title: "zsh", subtitle: "~/Development/site")],
                lastActivityAt: ago(40)
            ),
            Workspace(
                id: "ws-photos", macID: "5b97a6f1-91c7", title: "photos", directory: "~/photos", branch: "main",
                tabs: [WorkspaceTab(id: "t-photos", kind: .terminal, title: "zsh", subtitle: "~/photos")],
                lastActivityAt: ago(3 * 24 * 60 + 10)
            ),
        ]
        let feed = [
            FeedEvent(
                id: "e1",
                kind: .question(QuestionPrompt(items: [
                    QuestionPrompt.Item(header: "Transport", question: "Which transport should be the default on cellular?", options: [
                        QuestionPrompt.Option(label: "WebRTC", detail: "Uses TURN when no direct path exists."),
                        QuestionPrompt.Option(label: "WireGuard", detail: "Falls back to the relay."),
                    ]),
                ])),
                workspaceID: "ws-cmux", tabID: "t-claude", agentName: "Claude", harness: "claude",
                markdown: "I finished the **link framing**. Before wiring the dialers I need one decision:\n\n- WebRTC is faster to connect\n- WireGuard keeps one tunnel for every service",
                quotedPrompt: "Make the transport layer switchable between WebRTC and WireGuard",
                createdAt: now.addingTimeInterval(-45)
            ),
            FeedEvent(
                id: "e2", kind: .agentResponse, workspaceID: "ws-web", tabID: "t-codex", agentName: "Codex", harness: "codex",
                markdown: "Fixed the pricing table overflow on small screens.\n\n```diff\n- grid-template-columns: repeat(3, 1fr);\n+ grid-template-columns: repeat(auto-fit, minmax(220px, 1fr));\n```\n\nAll 14 tests pass.",
                quotedPrompt: "the pricing page breaks on iPhone SE",
                createdAt: now.addingTimeInterval(-600)
            ),
            FeedEvent(
                id: "e3", kind: .permission(options: ["Allow once", "Always allow", "Deny"]), workspaceID: "ws-cmux", tabID: "t-claude",
                agentName: "Claude", harness: "claude",
                markdown: "Run `cargo test -p cmux-mobile-link`?",
                quotedPrompt: "run the tests", createdAt: now.addingTimeInterval(-1200)
            ),
        ]
        // CMUX_MOBILE_MOCK_BARE_ROWS=1: two idle workspaces with no branch and no
        // folder, whose rows have nothing on line 2 (before/after captures).
        // CMUX_MOBILE_MOCK_TERMINAL_AGENTS=1: first, two workspaces whose terminal runs Claude Code
        // or Codex (Toggle Terminal and Chat's pairs; tab links tab_…10 and tab_…20).
        let terminalAgents = ProcessInfo.processInfo.environment["CMUX_MOBILE_MOCK_TERMINAL_AGENTS"] == "1" ? [
            Workspace(id: "ws-term-claude", macID: "mac-studio", title: "relay", directory: "~/Development/relay", branch: "main",
                      tabs: [WorkspaceTab(id: "t-term-claude", kind: .terminal, title: "claude", subtitle: "~/Development/relay",
                                          harness: "claude-code")],
                      lastActivityAt: ago(2)),
            Workspace(id: "ws-term-codex", macID: "mac-studio", title: "parser", directory: "~/Development/parser", branch: "main",
                      tabs: [WorkspaceTab(id: "t-term-codex", kind: .terminal, title: "codex", subtitle: "~/Development/parser",
                                          harness: "codex")],
                      lastActivityAt: ago(4)),
        ] : []
        let bare = ProcessInfo.processInfo.environment["CMUX_MOBILE_MOCK_BARE_ROWS"] == "1" ? [
            Workspace(id: "ws-bare-1", macID: "mac-studio", title: "scratch", directory: "",
                      tabs: [WorkspaceTab(id: "t-bare-1", kind: .terminal, title: "zsh")], lastActivityAt: ago(8)),
            Workspace(id: "ws-bare-2", macID: "mac-studio", title: "notes to self", directory: "",
                      tabs: [WorkspaceTab(id: "t-bare-2", kind: .terminal, title: "zsh")], lastActivityAt: ago(20)),
        ] : []
        // CMUX_MOBILE_MOCK_STRIP=1: first, `ws-strip`, three panes of tabs of every kind and title
        // length for the paged strip's captures (PagedTabStripUITests).
        let strip = ProcessInfo.processInfo.environment["CMUX_MOBILE_MOCK_STRIP"] == "1" ? [Self.mockStripWorkspace(now: now)] : []
        // CMUX_MOBILE_MOCK_COLD=K (with CMUX_MOBILE_MOCK_COLD_TABS=M, default 24): after the strip, K
        // workspaces `ws-cold-0` ... of M mixed tabs each, none opened yet this launch (the tab
        // grid's stress bench opens each once: a grid whose cards have no pictures yet).
        let environment = ProcessInfo.processInfo.environment
        let cold = (0..<min(environment["CMUX_MOBILE_MOCK_COLD"].flatMap(Int.init) ?? 0, 40)).map { k in
            Self.mockColdWorkspace(k, tabs: environment["CMUX_MOBILE_MOCK_COLD_TABS"].flatMap(Int.init) ?? 24, now: now)
        }
        var all = (strip + cold + terminalAgents + workspaces + bare).enumerated().map { Self.mockLinkIDs($1, index: $0) }
        // CMUX_MOBILE_MOCK_GROUPS=1: the Mac Studio's rows in its sidebar order, with two of its
        // workspace groups (GroupCollapseUITests).
        if ProcessInfo.processInfo.environment["CMUX_MOBILE_MOCK_GROUPS"] == "1" { all = Self.mockGroups(all) }
        // CMUX_MOBILE_MOCK_ARCHIVE_PIN=1 (with the groups): the Mac's archive and pin-in-group marks
        // (ArchivePinInGroupUITests).
        if ProcessInfo.processInfo.environment["CMUX_MOBILE_MOCK_ARCHIVE_PIN"] == "1" { all = Self.mockArchivePin(all) }
        // CMUX_MOBILE_MOCK_PINNED_PARITY=1 | reordered | unpinned: the Mac Studio's rows arranged from a
        // sidebar document through the phone's own parser (PinnedParityUITests).
        if let variant = ProcessInfo.processInfo.environment["CMUX_MOBILE_MOCK_PINNED_PARITY"], !variant.isEmpty {
            all = Self.mockPinnedParity(all, variant: variant)
        }
        return AppStore(teams: teams, activeTeamID: "team-manaflow", workspaces: all.filter { !(DemoTour.current?.hiddenWorkspaces.contains($0.id) ?? false) }, feed: feed, tabMemory: tabMemory, groupFolds: groupFolds)
    }

    /// `ws-strip`: a pane of six tabs (agents, terminals, a page; one-word to truncated titles), a
    /// pane of one terminal, and a pane of two.
    public static func mockStripWorkspace(now: Date) -> Workspace {
        let folder = "~/Development/cmux"
        var workspace = Workspace(
            id: "ws-strip", macID: "mac-studio", title: "strip", directory: folder, branch: "feat-paged-tabs",
            tabs: [
                WorkspaceTab(id: "t-strip-wellbeing", kind: .agent, title: "Well-being check", subtitle: "Say hi", harness: "claude",
                             agentStatus: .waiting),
                WorkspaceTab(id: "t-strip-ho", kind: .agent, title: "Ho", subtitle: "Short title", harness: "codex"),
                WorkspaceTab(id: "t-strip-greeting", kind: .agent, title: "Greeting Message", subtitle: "Say hey", harness: "claude",
                             agentStatus: .working),
                WorkspaceTab(id: "t-strip-zsh", kind: .terminal, title: "zsh", subtitle: folder),
                WorkspaceTab(id: "t-strip-docs", kind: .browser, title: "Swift docs", subtitle: "developer.apple.com",
                             url: URL(string: "https://developer.apple.com/documentation/swiftui")),
                WorkspaceTab(id: "t-strip-long", kind: .terminal,
                             title: "A very long tab title that never fits in one chip", subtitle: folder),
                WorkspaceTab(id: "t-strip-solo", kind: .terminal, title: "server", subtitle: "localhost:3000"),
                WorkspaceTab(id: "t-strip-tests", kind: .terminal, title: "tests", subtitle: folder),
                WorkspaceTab(id: "t-strip-git", kind: .terminal, title: "git", subtitle: folder),
            ],
            lastActivityAt: now.addingTimeInterval(-20), activeTabID: "t-strip-wellbeing"
        )
        workspace.layout = WorkspaceLayout(screens: [WorkspaceLayout.Screen(id: 1, isActive: true, panes: [
            WorkspaceLayout.Pane(id: 1, tabIDs: ["t-strip-wellbeing", "t-strip-ho", "t-strip-greeting", "t-strip-zsh", "t-strip-docs",
                                                 "t-strip-long"], activeTabID: "t-strip-wellbeing", isFocused: true),
            WorkspaceLayout.Pane(id: 2, tabIDs: ["t-strip-solo"], activeTabID: "t-strip-solo"),
            WorkspaceLayout.Pane(id: 3, tabIDs: ["t-strip-tests", "t-strip-git"], activeTabID: "t-strip-tests"),
        ], root: .split(id: 9, axis: .horizontal, ratio: 0.5, first: .pane(1),
                        second: .split(id: 10, axis: .vertical, ratio: 0.5, first: .pane(2), second: .pane(3))))])
        // CMUX_MOBILE_MOCK_STRIP_PANES=1 or 2: the same nine tabs in one pane, or in two (the first
        // pane's six, then server, tests and git), for the strip's 1, 2 and 3 pane captures.
        let ids = workspace.tabs.map(\.id)
        switch ProcessInfo.processInfo.environment["CMUX_MOBILE_MOCK_STRIP_PANES"] {
        case "1":
            workspace.layout = WorkspaceLayout(screens: [WorkspaceLayout.Screen(id: 1, isActive: true, panes: [
                WorkspaceLayout.Pane(id: 1, tabIDs: ids, activeTabID: ids[0], isFocused: true),
            ], root: .pane(1))])
        case "2":
            workspace.layout = WorkspaceLayout(screens: [WorkspaceLayout.Screen(id: 1, isActive: true, panes: [
                WorkspaceLayout.Pane(id: 1, tabIDs: Array(ids[..<6]), activeTabID: ids[0], isFocused: true),
                WorkspaceLayout.Pane(id: 2, tabIDs: Array(ids[6...]), activeTabID: ids[6]),
            ], root: .split(id: 9, axis: .horizontal, ratio: 0.5, first: .pane(1), second: .pane(2)))])
        default:
            break
        }
        // CMUX_MOBILE_MOCK_STRIP_ACTIVE_ID=<tab id>: the workspace opens on that tab instead of the
        // first (PageMenuVariantsUITests opens each kind's page with no paging on the way).
        if let id = ProcessInfo.processInfo.environment["CMUX_MOBILE_MOCK_STRIP_ACTIVE_ID"], ids.contains(id),
           var layout = workspace.layout, !layout.screens.isEmpty,
           let pane = layout.screens[0].panes.firstIndex(where: { $0.tabIDs.contains(id) }) {
            for index in layout.screens[0].panes.indices { layout.screens[0].panes[index].isFocused = index == pane }
            layout.screens[0].panes[pane].activeTabID = id
            workspace.layout = layout
            workspace.activeTabID = id
        }
        // CMUX_MOBILE_MOCK_STRIP_TABS=N: one pane of N generated tabs instead (the quick slide's
        // captures: 3, 12, 40), `t-strip-g0` ... `t-strip-g<N-1>`, the last titled "Last tab". One
        // pane: the strip lists every pane's tabs, and its last tab is the pane's.
        if let n = ProcessInfo.processInfo.environment["CMUX_MOBILE_MOCK_STRIP_TABS"].flatMap(Int.init), n > 0 {
            let generated = Self.mockStripTabs(count: min(n, 200), folder: folder)
            workspace.tabs = generated
            workspace.activeTabID = generated[0].id
            workspace.layout = WorkspaceLayout(screens: [WorkspaceLayout.Screen(id: 1, isActive: true, panes: [
                WorkspaceLayout.Pane(id: 1, tabIDs: generated.map(\.id), activeTabID: generated[0].id, isFocused: true),
            ], root: .pane(1))])
        }
        // CMUX_MOBILE_MOCK_STRIP_TITLES=KIND:TITLE|KIND:TITLE...: one pane of exactly those tabs instead
        // (KIND terminal, agent or browser; "_" stands for a space), the titles agents set themselves
        // ("bakery-site", "Claude Code"), for the top bar's captures (NewTabTitleFitUITests). The current
        // tab is the last unless CMUX_MOBILE_MOCK_STRIP_ACTIVE=N (from 0) names another.
        let environment = ProcessInfo.processInfo.environment
        if let spec = environment["CMUX_MOBILE_MOCK_STRIP_TITLES"], !spec.isEmpty {
            let tabs = spec.split(separator: "|").enumerated().map { i, entry in
                let parts = entry.split(separator: ":", maxSplits: 1).map(String.init)
                let kind = WorkspaceTab.Kind(rawValue: parts.first ?? "") ?? .terminal
                let title = (parts.count > 1 ? parts[1] : parts[0]).replacingOccurrences(of: "_", with: " ")
                return WorkspaceTab(id: "t-strip-n\(i)", kind: kind, title: title, subtitle: folder,
                                    harness: kind == .agent ? "codex" : nil,
                                    url: kind == .browser ? URL(string: "http://localhost:5173") : nil)
            }
            let active = environment["CMUX_MOBILE_MOCK_STRIP_ACTIVE"].flatMap(Int.init).map { min(max(0, $0), tabs.count - 1) }
                ?? tabs.count - 1
            workspace.tabs = tabs
            workspace.activeTabID = tabs[active].id
            workspace.layout = WorkspaceLayout(screens: [WorkspaceLayout.Screen(id: 1, isActive: true, panes: [
                WorkspaceLayout.Pane(id: 1, tabIDs: tabs.map(\.id), activeTabID: tabs[active].id, isFocused: true),
            ], root: .pane(1))])
        }
        // CMUX_MOBILE_MOCK_STRIP_TITLE=TITLE: the workspace's name ("_" stands for a space), for the
        // grid's top bar with a three-letter name and a sixty-character one (TabSelectBarUITests).
        if let title = environment["CMUX_MOBILE_MOCK_STRIP_TITLE"], !title.isEmpty {
            workspace.title = title.replacingOccurrences(of: "_", with: " ")
        }
        return workspace
    }

    /// The Mac's two workspace groups in mock mode: "Ship" (open) holds cmux.com, cmux-next-ios and
    /// fleet; "Docs" (folded) holds design system and blog. The Mac Studio's rows take its sidebar
    /// order (their list order), so the Workspaces list shows them in runs under the headers.
    public static let mockShipGroup = MacWorkspaceGroup(id: "grp_mock_ship", name: "Ship", color: "green", index: 0)
    public static let mockDocsGroup = MacWorkspaceGroup(id: "grp_mock_docs", name: "Docs", color: "purple", isCollapsed: true, index: 1)
    /// Two groups no workspace is in (`CMUX_MOBILE_MOCK_EMPTY_GROUPS=1`, EmptyGroupFoldUITests), drawn
    /// after Docs and before "release 0.64" (the Mac Studio's eighth row): "Later" open, "Archive" folded.
    public static let mockLaterGroup = MacWorkspaceGroup(id: "grp_mock_later", name: "Later", color: "orange", index: 2, topIndex: 7)
    public static let mockArchiveGroup = MacWorkspaceGroup(id: "grp_mock_archive", name: "Archive", color: "cyan", isCollapsed: true,
                                                           index: 3, topIndex: 7)

    /// The groups the mock Mac Studio lists with `CMUX_MOBILE_MOCK_EMPTY_GROUPS=1` (and
    /// `CMUX_MOBILE_MOCK_GROUPS=1`): Ship and Docs, which hold rows, then the two empty groups.
    public static var mockListedGroups: [String: [MacWorkspaceGroup]] {
        ["mac-studio": [mockShipGroup, mockDocsGroup, mockLaterGroup, mockArchiveGroup]]
    }

    /// The Mac's marks on the grouped mock rows, in the order its document keeps them: in Ship,
    /// cmux-next-ios pinned inside the group (first), then cmux.com, then fleet archived (last);
    /// Docs archived as a group, so both its rows draw dimmed.
    public static func mockArchivePin(_ rows: [Workspace]) -> [Workspace] {
        let web = rows.first { $0.id == "ws-web" }?.sidebarIndex
        let ios = rows.first { $0.id == "ws-ios" }?.sidebarIndex
        return rows.map { row in
            var row = row
            switch row.id {
            case "ws-ios":
                row.isPinnedInGroup = true
                row.sidebarIndex = web ?? row.sidebarIndex
            case "ws-web": row.sidebarIndex = ios ?? row.sidebarIndex
            case "ws-infra": row.isArchived = true
            case "ws-design", "ws-blog":
                row.isArchived = true
                row.group?.isArchived = true
            default: break
            }
            return row
        }
    }

    /// The Mac Studio's sidebar document for the Pinned parity captures, read by the phone's own parser
    /// (`SidebarArrangement.document`, then `apply`), over rows no agent waits on (a waiting row lists
    /// in Needs You): release 0.64 and design system at the top of the Pinned band, a pinned group
    /// "Launch" holding fleet (its member's order key sorts before the band's), and in the machine
    /// section Ship (cmux.com, cmux-next-ios pinned in the group) and Docs (blog pinned in the group).
    /// The Mac's Pinned section: release 0.64, design system (cmux-next-ios and blog stay in their
    /// groups with a pin). `reordered`: design system moved above release 0.64 on the Mac; `unpinned`:
    /// cmux-next-ios unpinned inside Ship on the Mac.
    public static func mockPinnedParityDocument(variant: String) -> [String: Any] {
        func ws(_ id: String, _ section: String, _ order: String, parent: String? = nil, pinned: Bool = false) -> [String: Any] {
            var item: [String: Any] = ["id": "itm_w_\(id)", "section": section, "order": order,
                                       "body": ["type": "workspace", "ref": ["session_id": "studio", "workspace_id": id]]]
            if let parent { item["parent"] = parent }
            if pinned { item["extra"] = ["pinned": true] }
            return item
        }
        func group(_ id: String, _ name: String, _ section: String, _ order: String) -> [String: Any] {
            ["id": "itm_g_\(id)", "section": section, "order": order, "body": ["type": "group", "name": name, "collapsed": false]]
        }
        let machine = "sec_m_studio"
        let items: [[String: Any]] = [
            ws("ws-release", "sec_pinned", "WW"),
            ws("ws-design", "sec_pinned", variant == "reordered" ? "V" : "X"),
            group("grp_mock_launch", "Launch", "sec_pinned", "e"),
            ws("ws-infra", "sec_pinned", "G", parent: "itm_g_grp_mock_launch"),
            group("grp_mock_ship", "Ship", machine, "M"),
            ws("ws-web", machine, "V", parent: "itm_g_grp_mock_ship"),
            ws("ws-ios", machine, "W", parent: "itm_g_grp_mock_ship", pinned: variant != "unpinned"),
            group("grp_mock_docs", "Docs", machine, "N"),
            ws("ws-blog", machine, "W", parent: "itm_g_grp_mock_docs", pinned: true),
        ]
        return ["revision": "1", "sections": [["id": "sec_pinned"], ["id": machine]], "items": items]
    }

    /// The Mac Studio's rows arranged by ``mockPinnedParityDocument(variant:)``; other Macs' rows as they are.
    public static func mockPinnedParity(_ rows: [Workspace], variant: String) -> [Workspace] {
        guard let doc = SidebarArrangement.document(mockPinnedParityDocument(variant: variant)) else { return rows }
        var studio = rows.filter { $0.macID == "mac-studio" }.map { row in
            var row = row
            row.resourceID = row.id
            return row
        }
        let arrangement = SidebarArrangement(rows: [], pins: doc.pins, groups: [mockShipGroup, mockDocsGroup],
                                             documentItems: doc.items, documentRows: doc.rows, documentGroups: doc.groups)
        arrangement.apply(to: &studio, registryID: "studio", legacyPinned: [])
        let byID = Dictionary(uniqueKeysWithValues: studio.map { ($0.id, $0) })
        return rows.map { byID[$0.id] ?? $0 }
    }

    public static func mockGroups(_ rows: [Workspace]) -> [Workspace] {
        let groups = ["ws-web": mockShipGroup, "ws-ios": mockShipGroup, "ws-infra": mockShipGroup,
                      "ws-design": mockDocsGroup, "ws-blog": mockDocsGroup]
        var place = 0
        return rows.map { row in
            guard row.macID == "mac-studio" else { return row }
            var row = row
            row.sidebarIndex = place
            place += 1
            row.group = groups[row.id]
            return row
        }
    }

    /// N tabs for one pane: terminals and agents by turns, short and long titles.
    static func mockStripTabs(count: Int, folder: String) -> [WorkspaceTab] {
        // CMUX_MOBILE_MOCK_STRIP_MIX=1: terminals, agent chats and web pages in turn, each titled
        // by its kind ("Terminal 1", "Chat 2", "Web 3"), the first a terminal (the tab grid's
        // stress bench picks a card of each kind by its title).
        if ProcessInfo.processInfo.environment["CMUX_MOBILE_MOCK_STRIP_MIX"] == "1" {
            return mockMixedTabs(count: count, prefix: "t-strip-g", folder: folder)
        }
        let names = ["build", "server", "logs", "tests", "git", "Refactor auth", "Fix flaky CI", "docs", "deploy", "Review PR",
                     "zsh", "Benchmarks", "release notes", "db shell", "Triage issues", "lint"]
        return (0..<count).map { i in
            let title = i == count - 1 ? "Last tab" : "\(names[i % names.count]) \(i + 1)"
            if i % 3 == 1 {
                return WorkspaceTab(id: "t-strip-g\(i)", kind: .agent, title: title, subtitle: "Agent \(i + 1)", harness: i % 2 == 0 ? "codex" : "claude")
            }
            return WorkspaceTab(id: "t-strip-g\(i)", kind: .terminal, title: title, subtitle: folder)
        }
    }

    /// `count` tabs of every kind in turn: a terminal, an agent chat, a web page.
    static func mockMixedTabs(count: Int, prefix: String, folder: String) -> [WorkspaceTab] {
        (0..<max(count, 1)).map { i in
            let id = "\(prefix)\(i)"
            switch i % 3 {
            case 0: return WorkspaceTab(id: id, kind: .terminal, title: "Terminal \(i + 1)", subtitle: folder)
            case 1: return WorkspaceTab(id: id, kind: .agent, title: "Chat \(i + 1)", subtitle: "Fix the flaky test \(i + 1)",
                                        harness: i % 2 == 0 ? "codex" : "claude")
            default: return WorkspaceTab(id: id, kind: .browser, title: "Web \(i + 1)", subtitle: "example.com",
                                         url: URL(string: "https://example.com/?tab=\(i + 1)"))
            }
        }
    }

    /// `ws-cold-<k>`: one pane of `tabs` mixed tabs (`CMUX_MOBILE_MOCK_COLD`).
    static func mockColdWorkspace(_ k: Int, tabs count: Int, now: Date) -> Workspace {
        let folder = "~/Development/cold-\(k)"
        let tabs = mockMixedTabs(count: min(max(count, 1), 200), prefix: "t-cold\(k)-", folder: folder)
        var workspace = Workspace(id: "ws-cold-\(k)", macID: "mac-studio", title: "cold \(k)", directory: folder, branch: "main",
                                  tabs: tabs, lastActivityAt: now.addingTimeInterval(-Double(30 + k)), activeTabID: tabs[0].id)
        workspace.layout = WorkspaceLayout(screens: [WorkspaceLayout.Screen(id: 1, isActive: true, panes: [
            WorkspaceLayout.Pane(id: 1, tabIDs: tabs.map(\.id), activeTabID: tabs[0].id, isFocused: true),
        ], root: .pane(1))])
        return workspace
    }

    /// Mac-style public ids for the samples, so cmux links resolve in mock mode
    /// (CmuxLink): workspace `n` is `ws_` + n in 32 hex digits, its tab `m` is
    /// `tab_` + n·16+m, all of a workspace's tabs share pane `pane_` + n (the first
    /// selected), and an agent tab's harness session is `mock-<tab id>`.
    static func mockLinkIDs(_ workspace: Workspace, index: Int) -> Workspace {
        func id(_ prefix: String, _ number: Int) -> String { prefix + String(format: "%032x", number) }
        var workspace = workspace
        workspace.resourceID = id("ws_", index + 1)
        for position in workspace.tabs.indices {
            let tab = workspace.tabs[position]
            workspace.tabs[position].linkIDs = WorkspaceTab.LinkIDs(
                tab: id("tab_", (index + 1) * 16 + position), pane: id("pane_", index + 1), isPaneSelected: position == 0,
                harnessSession: tab.isAgent ? "mock-\(tab.id)" : nil)
        }
        return workspace
    }
}
#endif
