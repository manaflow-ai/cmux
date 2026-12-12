import Foundation

/// The moments that come up most and matter most. Each has two or three variants.
extension ChiefWidgetCatalog {
    static let top: [ChiefWidgetUseCase] = [subagentReport, decision, mergeHoldMany, agentProgress, approve, needsYou]

    // 1. A subagent finished: what it did, where it landed, the proof, one next step.
    static let subagentReport = ChiefWidgetUseCase(
        id: "subagent-report", title: "Agent report",
        purpose: "A finished agent's report as one card: state, what landed, proof, the one next step.",
        lookAt: "The state reads first (Done, green dot); the commit range and proof are rows, not prose.",
        mentions: 11_499, value: 5,
        variants: [
            .init(name: "Report card", lead: "a1506 is done.", widget: ChiefWidget(
                id: "report", title: "Hook error fixed at the cause", subtitle: "a1506 · 42 min", symbol: "checkmark.seal",
                tone: .success,
                blocks: [
                    .rows([
                        ChiefWidgetRow(id: "landed", status: .success, symbol: "arrow.triangle.merge", title: "Landed", value: "838078a..2af1f65"),
                        ChiefWidgetRow(id: "tests", status: .success, symbol: "checkmark.circle", title: "8 new tests", value: "pass"),
                        ChiefWidgetRow(id: "reds", status: .attention, symbol: "exclamationmark.triangle", title: "3 old reds, not in touched files",
                                       value: "a1184"),
                    ]),
                ],
                actions: [openButton("Open dev build", "hook-error-fix · 2af1f65 · built 6 min ago", target: "http://127.0.0.1:17320/hook-error-fix",
                                    symbol: "play.fill"),
                               quiet("diff", "View diff · +86 −12", "open the diff", symbol: "plus.forwardslash.minus",
                                     target: "https://github.com/manaflow-ai/cmux/pull/75190/files")])),
            .init(name: "One line", lead: "a1506 is done.", widget: ChiefWidget(
                id: "report-line", title: "a1506 · Done", subtitle: "Hook error fixed · merged 838078a..2af1f65 · 8 tests pass",
                symbol: "checkmark.seal", tone: .success,
                actions: [openButton("Open #75190", "Merged · 8 tests pass", target: "https://github.com/manaflow-ai/cmux/pull/75190",
                                    symbol: "arrow.triangle.merge")])),
        ])

    // 2. A decision with options, the default already picked.
    static let decision = ChiefWidgetUseCase(
        id: "decision", title: "Decision with a default",
        purpose: "One question, each option in full, Chief's pick already selected, so one tap confirms it.",
        lookAt: "The default is picked and marked; the primary button says what happens, not \"OK\".",
        mentions: 3_069, value: 5,
        variants: [
            .init(name: "List", lead: "Which safe-browsing source should cmux use?", widget: ChiefWidget(
                id: "decision-list", title: "Safe-browsing source", symbol: "shield.lefthalf.filled",
                blocks: [.options(ChiefWidgetOptionGroup(id: "source", options: [
                    option("paid", "Commercial lookup API", "Allowed in a paid app", value: "$0.50 / 1k"),
                    option("free", "Free lookup list", "Non-commercial use only", value: "Free"),
                ], picked: ["paid"], recommended: "paid"))],
                actions: [primary("Use commercial API", "use the commercial lookup API", detail: "$0.50 per 1,000 lookups · about $4/month",
                                       symbol: "checkmark"),
                               quiet("later", "Ask me tomorrow", "ask me tomorrow", symbol: "clock")],
                footnote: "Default picked: the free list's license forbids a paid app.")),
            .init(name: "Segmented", lead: "Which safe-browsing source should cmux use?", widget: ChiefWidget(
                id: "decision-seg", title: "Safe-browsing source", subtitle: "The free list is non-commercial only.",
                blocks: [.options(ChiefWidgetOptionGroup(id: "source", style: .segmented, options: [
                    option("paid", "Commercial API"), option("free", "Free list"),
                ], picked: ["paid"], recommended: "paid"))],
                actions: [primary("Use commercial API", "use the commercial lookup API", symbol: "checkmark")])),
            .init(name: "Tiles", lead: "Which safe-browsing source should cmux use?", widget: ChiefWidget(
                id: "decision-tiles", title: "Safe-browsing source",
                blocks: [.options(ChiefWidgetOptionGroup(id: "source", style: .tiles, options: [
                    option("paid", "Commercial API", "Paid apps OK", value: "$0.50 / 1k", symbol: "building.columns"),
                    option("free", "Free list", "Non-commercial", value: "Free", symbol: "gift"),
                ], picked: ["paid"], recommended: "paid"))],
                actions: [primary("Use commercial API", "use the commercial lookup API", detail: "Starts on the next nightly", symbol: "checkmark")])),
        ])

    // 3. Merge or hold across many pull requests.
    static let mergeHoldMany = ChiefWidgetUseCase(
        id: "merge-hold", title: "Merge or hold",
        purpose: "Every pull request that waits on the person, each with Merge | Hold already set, one Apply.",
        lookAt: "Each row is one PR with its checks; the picks are pre-set; one Apply button sends them all.",
        mentions: 2_900, value: 5,
        variants: [
            .init(name: "Rows with Merge | Hold", lead: "5 PRs are green and wait on you.", widget: ChiefWidget(
                id: "merge-rows", title: "5 pull requests wait on you", symbol: "arrow.triangle.merge",
                blocks: [.rows([
                    ChiefWidgetRow(id: "74358", status: .success, title: "#74358 Cmd+Enter steers queued", detail: "7/7 green · small",
                                   choice: mergeHold("74358", merge: true)),
                    ChiefWidgetRow(id: "74323", status: .success, title: "#74323 Unread shortcut", detail: "72 green · small",
                                   choice: mergeHold("74323", merge: true)),
                    ChiefWidgetRow(id: "74889", status: .success, title: "#74889 PTY fix", detail: "72 green · small",
                                   choice: mergeHold("74889", merge: true)),
                    ChiefWidgetRow(id: "75438", status: .attention, title: "#75438 Chief voice", detail: "big · needs dogfood",
                                   choice: mergeHold("75438", merge: false)),
                    ChiefWidgetRow(id: "74444", status: .attention, title: "#74444 Profanity check", detail: "CLA pending",
                                   choice: mergeHold("74444", merge: false)),
                ])],
                actions: [primary("Merge 3, hold 2", "apply the merge and hold picks", detail: "#74358 · #74323 · #74889 merge now",
                                       symbol: "arrow.triangle.merge")],
                footnote: "Defaults: small and green merge; big or pending hold.")),
            .init(name: "Checklist", lead: "5 PRs are green and wait on you.", widget: ChiefWidget(
                id: "merge-check", title: "Merge these?",
                blocks: [.options(ChiefWidgetOptionGroup(id: "prs", mode: .many, options: [
                    option("74358", "#74358 Cmd+Enter steers queued", "7/7 green"),
                    option("74323", "#74323 Unread shortcut", "72 green"),
                    option("74889", "#74889 PTY fix", "72 green"),
                    option("75438", "#75438 Chief voice", "big · needs dogfood"),
                    option("74444", "#74444 Profanity check", "CLA pending"),
                ], picked: ["74358", "74323", "74889"]))],
                actions: [primary("Merge 3 pull requests", "merge the checked pull requests", detail: "Squash · all checks green",
                                       symbol: "arrow.triangle.merge"),
                               quiet("hold", "Hold all 5", "hold all", symbol: "pause")])),
            .init(name: "One at a time", lead: "5 PRs are green and wait on you.", widget: ChiefWidget(
                id: "merge-stack", title: "#74358 Cmd+Enter steers queued", subtitle: "1 of 5 · 7/7 green · 84 lines",
                symbol: "arrow.triangle.merge",
                blocks: [.metrics([
                    ChiefWidgetMetric(id: "checks", label: "Checks", value: "7/7"),
                    ChiefWidgetMetric(id: "size", label: "Lines", value: "84"),
                    ChiefWidgetMetric(id: "age", label: "Waiting", value: "2 d"),
                ])],
                actions: [quiet("hold", "Hold", "hold #74358", symbol: "pause"),
                               quiet("open", "Open #74358", "open #74358", symbol: "arrow.up.right",
                                     target: "https://github.com/manaflow-ai/cmux/pull/74358"),
                               primary("Merge #74358", "merge #74358", symbol: "arrow.triangle.merge")])),
        ])

    // 4. What every agent is doing, how far along.
    static let agentProgress = ChiefWidgetUseCase(
        id: "agent-progress", title: "Agents at work",
        purpose: "The status reply (\"~85% done\") as live bars: one row per agent, what it does, how far.",
        lookAt: "Percent and the one-word phase per agent; a blocked agent is the only colored row.",
        mentions: 2_642, value: 5,
        variants: [
            .init(name: "Bars", lead: "~78% done overall.", widget: ChiefWidget(
                id: "progress-bars", title: "4 agents working", symbol: "person.3.sequence",
                blocks: [.progress([
                    ChiefWidgetProgress(id: "a1511", label: "a1511 · Vim mode fix", fraction: 0.9, detail: "CI running"),
                    ChiefWidgetProgress(id: "a1485", label: "a1485 · Combined build", fraction: 0.6, detail: "4th in queue"),
                    ChiefWidgetProgress(id: "a1495", label: "a1495 · git CPU", fraction: 1, detail: "Done", tone: .success),
                    ChiefWidgetProgress(id: "a1472", label: "a1472 · Build fixes", fraction: 0.35, detail: "Blocked: restore race",
                                        tone: .attention),
                ])],
                actions: [openButton("Open a1472's workspace", "Blocked 12 min on a restore race", target: "cmux://workspace/a1472",
                                    symbol: "rectangle.stack")])),
            .init(name: "Timeline", lead: "a1485 is building the combined dogfood build.", widget: ChiefWidget(
                id: "progress-timeline", title: "Combined dogfood build", subtitle: "a1485 · 60%",
                blocks: [.timeline([
                    ChiefWidgetTimelineItem(id: "1", time: "21:02", title: "Tree pushed", detail: "19 PRs folded in", state: .done),
                    ChiefWidgetTimelineItem(id: "2", time: "21:40", title: "Fast build failed", detail: "Restore race; fix in review", state: .failed),
                    ChiefWidgetTimelineItem(id: "3", time: "now", title: "Fleet build", detail: "4th in queue", state: .now),
                    ChiefWidgetTimelineItem(id: "4", time: "~23:30", title: "Dev build link", state: .next),
                ])],
                actions: [primary("Tell me when it is up", "tell me when the build is up", detail: "About 23:30 · a notification and a message",
                                       symbol: "bell")])),
        ])

    // 5. Approve an action that needs the person, with Touch ID.
    static let approve = ChiefWidgetUseCase(
        id: "approve", title: "Approve with Touch ID",
        purpose: "A step only the person may allow (a destructive or money step), proved with Touch ID or Face ID (its risk is typed).",
        lookAt: "What happens and what it touches are rows; the one button carries the Touch ID glyph (Face ID on the iPhone).",
        mentions: 1_859, value: 5,
        variants: [
            .init(name: "Card", lead: "a1397 wants to delete 2 idle Cloud machines.", widget: ChiefWidget(
                id: "approve-card", title: "Delete 2 idle Cloud machines", subtitle: "Asked by a1397", symbol: "trash",
                tone: .danger,
                blocks: [.rows([
                    ChiefWidgetRow(id: "vm1", symbol: "server.rack", title: "build-lane-14", detail: "idle 3 d", value: "$1.90/day"),
                    ChiefWidgetRow(id: "vm2", symbol: "server.rack", title: "build-lane-22", detail: "idle 5 d", value: "$1.90/day"),
                ])],
                actions: [destroy("Delete 2 machines", "delete both machines", detail: "Saves $3.80/day · no disk backup"),
                          quiet("deny", "Keep them", "deny", symbol: "xmark")])),
            .init(name: "Compact", lead: "a1397 wants to delete 2 idle Cloud machines.", widget: ChiefWidget(
                id: "approve-compact", title: "Delete 2 idle machines?", subtitle: "build-lane-14, build-lane-22 · saves $3.80/day",
                symbol: "trash", tone: .danger,
                actions: [quiet("deny", "Keep", "deny", symbol: "xmark"),
                          ChiefWidgetAction(id: "allow", label: "Delete both", role: .destructive,
                                            reply: "delete both machines", symbol: "trash")])),
        ])

    // 6. Everything that waits on the person, in one place.
    static let needsYou = ChiefWidgetUseCase(
        id: "needs-you", title: "Needs you",
        purpose: "The \"Needs you\" list: each item a self-contained question with its options in place.",
        lookAt: "Each row answers in place (chips); nothing points to text elsewhere.",
        mentions: 1_412, value: 5,
        variants: [
            .init(name: "Inline answers", lead: "3 things need you.", widget: ChiefWidget(
                id: "needs-inline", title: "Needs you", symbol: "hand.raised", tone: .attention,
                blocks: [.rows([
                    ChiefWidgetRow(id: "apple", status: .attention, title: "Accept the developer invite",
                                   detail: "Expires Dec 7, 01:38", choice: ChiefWidgetOptionGroup(
                                       id: "apple", style: .chips, options: [option("open", "Open invite")], picked: [])),
                    ChiefWidgetRow(id: "builds", title: "Build machines", detail: "Faster builds cost more",
                                   choice: ChiefWidgetOptionGroup(id: "builds", style: .chips, options: [
                                       option("spot", "Spot $9/day"), option("ondemand", "On-demand $50/day"),
                                   ], picked: ["spot"], recommended: "spot")),
                    ChiefWidgetRow(id: "75438", title: "#75438 Chief voice", detail: "Big; dogfood first",
                                   choice: mergeHold("75438", merge: false)),
                ])],
                actions: [primary("Send 3 answers", "send the picked answers", symbol: "paperplane")])),
            .init(name: "One at a time", lead: "3 things need you.", widget: ChiefWidget(
                id: "needs-stack", title: "Accept the developer invite", subtitle: "1 of 3 · expires Dec 7, 01:38",
                symbol: "hand.raised", tone: .attention,
                blocks: [.text(ChiefWidgetText("Only you can accept it: the invite is in your email."))],
                actions: [openButton("Accept invite", "In your email · expires Dec 7, 01:38", target: "https://appleid.apple.com", symbol: "envelope.open"),
                               quiet("skip", "Next: build machines", "next item", symbol: "chevron.right")])),
        ])
}
