import Foundation

/// The agents' own moments: stopped or stuck, review findings, conflicts, regressions, issues to fix, flaky
/// tests, a plan before starting agents, a rule Chief learned, a move to Cloud, a combined build, a busy Mac,
/// upgrades and advisories. Each one came up in Chief's chat (Oct 7 to Dec 5, 2026); the mentions count the
/// messages that match its pattern.
extension ChiefWidgetCatalog {
    static let agents: [ChiefWidgetUseCase] = [agentStopped, reviewFindings, rebaseConflict, regression, issueFix, flakyTest,
                                               agentStart, memoryRule, moveChat, combinedBuild, cpuHog, depUpgrade,
                                               securityAdvisory]

    // "[a1458] stopped after a retryable error (429)", "(failed: agent process closed)", "[a329] looks stuck: no
    // progress for 15m".
    static let agentStopped = ChiefWidgetUseCase(
        id: "agent-stopped", title: "Agent stopped or stuck",
        purpose: "Agents that stopped (rate limit, closed process) or went quiet, with one Restart that resumes each in its tab.",
        lookAt: "Each agent is a row with the reason in plain words; Restart names how many and where they resume.",
        mentions: 2_428, value: 5,
        variants: [
            .init(name: "Stopped", lead: "3 agents stopped.", widget: ChiefWidget(
                id: "stopped", title: "3 agents stopped", symbol: "exclamationmark.arrow.circlepath", tone: .attention,
                blocks: [.rows([
                    ChiefWidgetRow(id: "a1458", status: .attention, title: "a1458 · Sidebar hover cards",
                                   detail: "Rate limit; its retries ran out", value: "4 min"),
                    ChiefWidgetRow(id: "a771", status: .attention, title: "a771 · Nightly unblock", detail: "Its process closed",
                                   value: "9 min"),
                    ChiefWidgetRow(id: "a1373", status: .attention, title: "a1373 · Tab switch speed", detail: "No free account; waits",
                                   value: "11 min"),
                ])],
                actions: [primary("Restart 3 agents", "restart the 3 stopped agents", detail: "Each resumes in its own tab, same task",
                                  symbol: "arrow.clockwise")])),
            .init(name: "Stuck", lead: "a329 looks stuck.", widget: ChiefWidget(
                id: "stuck", title: "a329 · no progress for 15 min", subtitle: "Vim mode fix", symbol: "hourglass.bottomhalf.filled",
                tone: .attention,
                blocks: [
                    .metrics([ChiefWidgetMetric(id: "quiet", label: "Quiet for", value: "15 min"),
                              ChiefWidgetMetric(id: "step", label: "Last step", value: "swift test")]),
                    .text(ChiefWidgetText("Test Suite 'VimModeTests' started\nwaiting for slot gui-1 (4 busy)", style: .mono)),
                ],
                actions: [primary("Restart a329", "restart a329", detail: "Same task · resumes in its tab", symbol: "arrow.clockwise"),
                          quiet("open", "Open its tab", "open a329", symbol: "arrow.up.right", target: "cmux://workspace/a329")])),
        ])

    // "I wait for the review result, then fix any findings".
    static let reviewFindings = ChiefWidgetUseCase(
        id: "review-findings", title: "Review findings",
        purpose: "A pull request's review as findings, each with Fix or Skip already set, one button to send.",
        lookAt: "Severity is the dot; each finding is one line with where it is; the picks are pre-set.",
        mentions: 812, value: 5,
        variants: [
            .init(name: "Fix or skip", lead: "The review of #75522 found 3 things.", widget: ChiefWidget(
                id: "findings", title: "#75522 · 3 findings", subtitle: "Correctness review", symbol: "checklist.checked",
                blocks: [.rows([
                    ChiefWidgetRow(id: "f1", status: .danger, title: "Window kept alive after close",
                                   detail: "ChiefWidgetsPlayground.swift:57", choice: fixSkip("f1", fix: true)),
                    ChiefWidgetRow(id: "f2", status: .attention, title: "Rank arg allows 0", detail: "args.rs:214",
                                   choice: fixSkip("f2", fix: true)),
                    ChiefWidgetRow(id: "f3", title: "Long file name truncates", detail: "Nit", choice: fixSkip("f3", fix: false)),
                ])],
                actions: [primary("Fix 2, skip 1", "fix the picked findings", detail: "a1512 pushes the fixes to #75522",
                                  symbol: "wrench.and.screwdriver")])),
            .init(name: "Verdict", lead: "The review of #75522 is in.", widget: ChiefWidget(
                id: "verdict", title: "Ship after 2 fixes", subtitle: "#75522 · 1 high, 1 medium, 1 nit", symbol: "checklist.checked",
                tone: .attention,
                actions: [primary("Fix and ship", "fix the findings and merge", detail: "Merges when the checks are green",
                                  symbol: "wrench.and.screwdriver"),
                          quiet("open", "Read findings", "open the review", symbol: "arrow.up.right",
                                target: "https://github.com/manaflow-ai/cmux/pull/75522")])),
        ])

    // "The land task is running: rebase, compile-check, push" and its conflicts.
    static let rebaseConflict = ChiefWidgetUseCase(
        id: "rebase-conflict", title: "Rebase conflict",
        purpose: "A rebase hit conflicts: which files, whose change, and who resolves them.",
        lookAt: "Files with both sides named; the default lets the agent resolve and rerun the tests.",
        mentions: 419, value: 4,
        variants: [.init(name: "Files", lead: "#74889 conflicts with the base.", widget: ChiefWidget(
            id: "conflict", title: "#74889 · 3 files conflict", subtitle: "Rebasing on feat-cmux-next", symbol: "arrow.triangle.branch",
            tone: .attention,
            blocks: [.rows([
                ChiefWidgetRow(id: "1", symbol: "doc", title: "PtySession.swift", detail: "Yours: read loop · base: #75102 buffer size"),
                ChiefWidgetRow(id: "2", symbol: "doc", title: "pty_bridge.rs", detail: "Both changed the close path"),
                ChiefWidgetRow(id: "3", symbol: "doc", title: "PtyTests.swift", detail: "Two new tests, same name"),
            ])],
            actions: [primary("Let a1402 resolve 3 files", "let the agent resolve the conflicts",
                              detail: "Keeps both changes · reruns the PTY tests", symbol: "arrow.triangle.merge"),
                      quiet("me", "I'll look", "I will resolve it", symbol: "hand.raised")]))])

    // "who caused the regression? point me to the commit".
    static let regression = ChiefWidgetUseCase(
        id: "regression", title: "Who broke it",
        purpose: "A regression traced to its first bad commit, with the pull request and a one-tap revert.",
        lookAt: "The bisect is a timeline; the first bad commit is red and names the PR and author.",
        mentions: 320, value: 4,
        variants: [.init(name: "Bisect", lead: "Found the commit that broke tab hover.", widget: ChiefWidget(
            id: "bisect", title: "Tab hover cards lag", subtitle: "Bisected 6 steps · 41 commits", symbol: "point.topleft.down.to.point.bottomright.curvepath",
            blocks: [.timeline([
                ChiefWidgetTimelineItem(id: "1", time: "838078a", title: "Good", detail: "Dec 3 nightly", state: .done),
                ChiefWidgetTimelineItem(id: "2", time: "9f2c1ab", title: "First bad: #74121 Sidebar hover cards",
                                        detail: "Merged Dec 4 · adds a 400 ms delay", state: .failed),
                ChiefWidgetTimelineItem(id: "3", time: "2af1f65", title: "Bad", detail: "Dec 5 nightly", state: .done),
            ])],
            actions: [primary("Fix forward on #74121", "fix it forward", detail: "Keeps the cards · drops the delay",
                              symbol: "wrench.and.screwdriver"),
                      quiet("commit", "Open 9f2c1ab", "open the commit", symbol: "arrow.up.right",
                            target: "https://github.com/manaflow-ai/cmux/commit/9f2c1ab")]))])

    // "https://github.com/manaflow-ai/cmux/issues/24760 fix it".
    static let issueFix = ChiefWidgetUseCase(
        id: "issue-fix", title: "Issue to fix",
        purpose: "A pasted issue link becomes the issue at a glance and one button that starts an agent on it.",
        lookAt: "Reporter, build and +1s are rows; the button says where the work goes.",
        mentions: 223, value: 5,
        variants: [.init(name: "Issue", lead: "Starting on #24760?", widget: ChiefWidget(
            id: "issue", title: "#24760 Tabs lose their title after restore", subtitle: "Open · bug · 3 days", symbol: "ladybug",
            blocks: [.rows([
                ChiefWidgetRow(id: "who", symbol: "person.crop.circle", title: "Reported by a user", detail: "macOS 26.6 · nightly Dec 4"),
                ChiefWidgetRow(id: "plus", symbol: "hand.thumbsup", title: "6 people have it"),
                ChiefWidgetRow(id: "near", symbol: "link", title: "Likely #73277", detail: "Session restore rewrite"),
            ])],
            actions: [primary("Start an agent on #24760", "start an agent on the issue", detail: "Own workspace · lands as a PR",
                              symbol: "play.fill"),
                      quiet("open", "Open issue", "open the issue", symbol: "arrow.up.right",
                            target: "https://github.com/manaflow-ai/cmux/issues/24760")]))])

    // "Rerunning ... to tell real failures from flakes caused by load".
    static let flakyTest = ChiefWidgetUseCase(
        id: "flaky-test", title: "Flaky or real",
        purpose: "A failing test with its pass rate here and on the base, so the call is made on numbers.",
        lookAt: "Pass rates side by side; one line says when it fails.",
        mentions: 223, value: 4,
        variants: [.init(name: "Pass rates", lead: "One red check looks like a flake.", widget: ChiefWidget(
            id: "flaky", title: "SessionRestoreTests.testOrder", subtitle: "Red on #74358", symbol: "dice",
            blocks: [
                .metrics([ChiefWidgetMetric(id: "base", label: "On the base", value: "4 of 5"),
                          ChiefWidgetMetric(id: "pr", label: "On #74358", value: "4 of 5")]),
                .text(ChiefWidgetText("It fails only under load: a 30 s timeout, never an assertion.")),
            ],
            actions: [primary("Quarantine and merge", "quarantine the test and merge", detail: "Files an issue · skips it until fixed",
                              symbol: "shield.lefthalf.filled"),
                      quiet("rerun", "Rerun 5 times", "rerun it 5 times", symbol: "arrow.clockwise")]))])

    // "start agent to do it", "have one new agent that owns everything about sidebar".
    static let agentStart = ChiefWidgetUseCase(
        id: "agent-start", title: "Agents to start",
        purpose: "Chief's plan before it starts agents: who does what, where it runs, what it costs.",
        lookAt: "One row per agent with its task and machine; the button says how many start.",
        mentions: 102, value: 5,
        variants: [.init(name: "Plan", lead: "Plan for the sidebar work:", widget: ChiefWidget(
            id: "plan", title: "3 agents", subtitle: "Each in its own workspace", symbol: "person.3",
            blocks: [.rows([
                ChiefWidgetRow(id: "1", symbol: "1.circle", title: "Hover cards: one card, crossfade", detail: "This Mac · Swift"),
                ChiefWidgetRow(id: "2", symbol: "2.circle", title: "Hover delay to 150 ms", detail: "This Mac · Swift"),
                ChiefWidgetRow(id: "3", symbol: "3.circle", title: "Width and spacing pass", detail: "Cloud machine · screenshots"),
            ])],
            actions: [primary("Start 3 agents", "start the 3 agents", detail: "High effort · about $6 · each gets a dev build",
                              symbol: "play.fill"),
                      quiet("edit", "Change plan", "change the plan", symbol: "pencil")]))])

    // "and then we should make cmd + i open the chief dock from now on".
    static let memoryRule = ChiefWidgetUseCase(
        id: "memory-rule", title: "Rule learned",
        purpose: "\"From now on …\" saved as a rule, shown back in Chief's words so the person can fix it.",
        lookAt: "The rule is the body text; where it applies is one row; Undo is quiet.",
        mentions: 66, value: 5,
        variants: [.init(name: "Rule", lead: "Saved.", widget: ChiefWidget(
            id: "rule", title: "New rule", symbol: "brain", tone: .success,
            blocks: [
                .text(ChiefWidgetText("Check every browser profile for a sign-in before asking you for a code.", style: .body)),
                .rows([ChiefWidgetRow(id: "scope", symbol: "person.3", title: "Applies to Chief and every agent", value: "From now on")]),
            ],
            actions: [quiet("undo", "Undo", "forget that rule", symbol: "arrow.uturn.backward"),
                      quiet("edit", "Edit rule", "edit the rule", symbol: "pencil")]))])

    // "fork yourself to the cloud so i dont have to lose u if it breaks".
    static let moveChat = ChiefWidgetUseCase(
        id: "move-chat", title: "Move Chief to Cloud",
        purpose: "Moving this chat to a Cloud machine, fork first, with the home copy live until it is verified.",
        lookAt: "Steps as a timeline; the home copy's state is always one row; nothing moves until the last step.",
        mentions: 74, value: 4,
        variants: [.init(name: "Steps", lead: "Moving to Cloud, safely:", widget: ChiefWidget(
            id: "move", title: "Chief to Cloud", subtitle: "The home copy stays live", symbol: "icloud.and.arrow.up",
            blocks: [.timeline([
                ChiefWidgetTimelineItem(id: "1", time: "1", title: "Fork to a Cloud machine", detail: "8 vCPU · about 12 s", state: .now),
                ChiefWidgetTimelineItem(id: "2", time: "2", title: "Talk to the fork until it is verified", state: .next),
                ChiefWidgetTimelineItem(id: "3", time: "3", title: "Move for real", detail: "Only after you say so", state: .next),
            ])],
            actions: [primary("Fork Chief to Cloud", "fork to cloud", detail: "About $0.30/h while it runs", symbol: "icloud.and.arrow.up")]))])

    // "make a mega PR with all the still open PRs ... lmk everything to verify in the one dev build".
    static let combinedBuild = ChiefWidgetUseCase(
        id: "combined-build", title: "Combined dev build",
        purpose: "Pick the open pull requests to fold into one dev build, so the person tries them all at once.",
        lookAt: "Checked PRs are the default; a red one is unchecked with its reason; the button gives the count and time.",
        mentions: 30, value: 4,
        variants: [.init(name: "Pick PRs", lead: "7 PRs wait for a dogfood.", widget: ChiefWidget(
            id: "combined", title: "Fold into one dev build", symbol: "square.stack.3d.up",
            blocks: [.options(ChiefWidgetOptionGroup(id: "prs", mode: .many, options: [
                option("75438", "#75438 Chief voice", "big"),
                option("75102", "#75102 PTY buffer", "small"),
                option("74121", "#74121 Sidebar hover cards", "medium"),
                option("75190", "#75190 Hook error fix", "small"),
                option("75511", "#75511 Theme picker", "red: 2 checks fail"),
            ], picked: ["75438", "75102", "74121", "75190"]))],
            actions: [primary("Build 4 into one dev build", "build the picked pull requests together",
                              detail: "About 25 min · one link to try them all", symbol: "hammer")]))])

    // "our cpu is super high rn pls fix, tell the agents to use cloud machines for build stuff maybe".
    static let cpuHog = ChiefWidgetUseCase(
        id: "cpu-hog", title: "Mac under load",
        purpose: "What is eating this Mac, by agent, and the move that frees it.",
        lookAt: "The load is the headline; the table names the agent behind each process.",
        mentions: 86, value: 4,
        variants: [.init(name: "Load", lead: "Your Mac is busy.", widget: ChiefWidget(
            id: "cpu", title: "Load 41 on 18 cores", symbol: "flame", tone: .danger,
            blocks: [.table(ChiefWidgetTable(columns: ["What", "Agent", "CPU"], rows: [
                ["swift-frontend", "a1440", "412%"], ["cargo", "a1388", "260%"], ["Chief", "", "3%"],
            ], numeric: [2]))],
            actions: [primary("Move builds to a Cloud machine", "move agent builds to the cloud",
                              detail: "Agents stop local builds · about $1.10/h", symbol: "cloud"),
                      quiet("pause", "Pause a1440", "pause a1440", symbol: "pause")]))])

    // "we also need to upgrade the ublock origin built into cmux".
    static let depUpgrade = ChiefWidgetUseCase(
        id: "dep-upgrade", title: "Upgrade",
        purpose: "A dependency upgrade: from and to, what changed, and one button that opens the PR.",
        lookAt: "Versions are the big numbers; the risk is one row.",
        mentions: 120, value: 3,
        variants: [.init(name: "Versions", lead: "The built-in content blocker is behind.", widget: ChiefWidget(
            id: "upgrade", title: "Content blocker", symbol: "shippingbox",
            blocks: [
                .metrics([ChiefWidgetMetric(id: "from", label: "In cmux", value: "1.58"),
                          ChiefWidgetMetric(id: "to", label: "Latest", value: "1.62")]),
                .rows([ChiefWidgetRow(id: "sec", status: .attention, title: "2 security fixes"),
                       ChiefWidgetRow(id: "break", status: .success, title: "No breaking changes")]),
            ],
            actions: [primary("Open upgrade PR", "upgrade it", detail: "An agent bumps it and runs the browser tests",
                              symbol: "arrow.up.circle")]))])

    // "remove the compromised eMudhra certificate ... help me do it".
    static let securityAdvisory = ChiefWidgetUseCase(
        id: "security-advisory", title: "Security advisory",
        purpose: "An advisory that needs a change on the person's Mac: what, why, and one approved fix.",
        lookAt: "Danger tone; what changes is a row; the fix carries Touch ID because it needs admin.",
        mentions: 40, value: 4,
        variants: [.init(name: "Fix", lead: "An advisory applies to this Mac.", widget: ChiefWidget(
            id: "advisory", title: "Remove a compromised certificate", subtitle: "From the system's trusted list", symbol: "lock.trianglebadge.exclamationmark",
            tone: .danger,
            blocks: [.rows([
                ChiefWidgetRow(id: "what", symbol: "doc.badge.gearshape", title: "1 certificate in cert.pem", detail: "Found on this Mac"),
                ChiefWidgetRow(id: "else", symbol: "checkmark.shield", title: "Nothing else uses it"),
            ])],
            actions: [primary("Fix on this Mac", "remove the certificate", detail: "Needs your admin password once", risk: .secret),
                      quiet("read", "Read advisory", "open the advisory", symbol: "arrow.up.right",
                            target: "https://support.apple.com/en-us/149555")]))])

    static func fixSkip(_ id: String, fix: Bool) -> ChiefWidgetOptionGroup {
        ChiefWidgetOptionGroup(id: id, style: .segmented,
                               options: [ChiefWidgetOption(id: "fix", label: "Fix"), ChiefWidgetOption(id: "skip", label: "Skip")],
                               picked: [fix ? "fix" : "skip"], recommended: fix ? "fix" : "skip")
    }
}
