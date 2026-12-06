import Foundation

/// Cost, machines, schedules, pictures, issues and housekeeping.
extension ChiefWidgetCatalog {
    static let ops: [ChiefWidgetUseCase] = [costUsage, designPick, fleetQueue, machines, budget, diff, deadline, schedule,
                                            modelPick, video, checklist, disk, digest, connect, issues, invite, workspace]

    static let costUsage = ChiefWidgetUseCase(
        id: "cost-usage", title: "Cost and usage",
        purpose: "What today cost and where it went, without a spreadsheet.",
        lookAt: "Today's total leads; the table is right-aligned numbers; no colors unless over budget.",
        mentions: 1_076, value: 4,
        variants: [.init(name: "Metrics and table", lead: "Today so far:", widget: ChiefWidget(
            id: "cost", title: "Spend today", symbol: "chart.bar",
            blocks: [
                .metrics([ChiefWidgetMetric(id: "today", label: "Today", value: "$41.20", delta: "−12%", spark: [52, 47, 49, 44, 41]),
                          ChiefWidgetMetric(id: "month", label: "This month", value: "$212")]),
                .table(ChiefWidgetTable(columns: ["Where", "Requests", "Cost"], rows: [
                    ["Chief", "1,204", "$18.10"], ["Agents", "8,930", "$19.40"], ["Machines", "6", "$3.70"],
                ], numeric: [1, 2])),
            ]))])

    static let designPick = ChiefWidgetUseCase(
        id: "design-pick", title: "Pick a design direction",
        purpose: "Variants side by side; tap the one to keep.",
        lookAt: "The picked direction has the ring; one Keep button names it.",
        mentions: 938, value: 4,
        variants: [.init(name: "Pick one", lead: "4 icon directions:", widget: ChiefWidget(
            id: "icons", title: "App icon directions", symbol: "paintbrush",
            blocks: [.images(ChiefWidgetImageGrid(columns: 4, items: [
                .init(id: "a", caption: "Glass", hue: 0.58), .init(id: "b", caption: "Mono", look: .dark, hue: 0.0),
                .init(id: "c", caption: "Warm", hue: 0.07), .init(id: "d", caption: "Mint", hue: 0.42),
            ], pick: ChiefWidgetOptionGroup(id: "icon", options: [option("a", "Glass"), option("b", "Mono"), option("c", "Warm"),
                                                                    option("d", "Mint")], picked: ["a"], recommended: "a")))],
            actions: [primary("Keep Glass", "keep the picked direction", detail: "Ships in the next dev build", symbol: "checkmark")]))])

    static let fleetQueue = ChiefWidgetUseCase(
        id: "fleet-queue", title: "Build queue",
        purpose: "Where a job is in the queue and why it waits.",
        lookAt: "Position and wait time are the numbers; the bottleneck is one quiet line.",
        mentions: 6_580, value: 3,
        variants: [.init(name: "Queue", lead: "Your build is queued.", widget: ChiefWidget(
            id: "queue", title: "Build queue", symbol: "tray.full",
            blocks: [
                .metrics([ChiefWidgetMetric(id: "pos", label: "Position", value: "4th"),
                          ChiefWidgetMetric(id: "wait", label: "Wait", value: "~18 min"),
                          ChiefWidgetMetric(id: "running", label: "Running", value: "106")]),
                .text(ChiefWidgetText("Bottleneck: compile checks (112 waiting).")),
            ],
            actions: [primary("Move my build up", "give my build higher priority", detail: "Next in line · about 3 min", symbol: "arrow.up.to.line")]))])

    static let machines = ChiefWidgetUseCase(
        id: "machines", title: "Machines",
        purpose: "Which machines are up, what runs on each, which one needs the person.",
        lookAt: "Status dots; the one red machine has its reason as the detail.",
        mentions: 5_890, value: 3,
        variants: [.init(name: "List", lead: "Your machines:", widget: ChiefWidget(
            id: "machines", title: "Machines", symbol: "desktopcomputer",
            blocks: [.rows([
                ChiefWidgetRow(id: "m1", status: .success, symbol: "laptopcomputer", title: "This Mac", detail: "Chief, 4 agents", value: "12%"),
                ChiefWidgetRow(id: "m2", status: .success, symbol: "macmini", title: "mini-2", detail: "Screenshots", value: "41%"),
                ChiefWidgetRow(id: "m3", status: .danger, symbol: "macmini", title: "mini-4", detail: "Disk full", value: "98%"),
                ChiefWidgetRow(id: "m4", status: .success, symbol: "cloud", title: "Cloud machine", detail: "Rust builds", value: "63%"),
            ])],
            actions: [primary("Free 61 GB on mini-4", "clean up mini-4's disk", detail: "Deletes old dev builds only", symbol: "internaldrive")]))])

    static let budget = ChiefWidgetUseCase(
        id: "budget", title: "Spend limit",
        purpose: "A cap the person sets once, with what it means today.",
        lookAt: "The slider's value is the big number; the line under it says what the cap stops.",
        mentions: 640, value: 4,
        variants: [.init(name: "Slider", lead: "Set a daily cap for agents?", widget: ChiefWidget(
            id: "cap", title: "Daily spend limit", symbol: "gauge.with.dots.needle.33percent",
            blocks: [.slider(ChiefWidgetSlider(id: "cap", label: "Stop new work at", min: 10, max: 200, step: 10, value: 80,
                                               format: "${v}/day", minLabel: "$10", maxLabel: "$200")),
                     .text(ChiefWidgetText("Today: $41 of $80. Running work always finishes."))],
            actions: [primary("Set $80/day limit", "set the daily limit", touchID: true)]))])

    static let diff = ChiefWidgetUseCase(
        id: "diff", title: "Diff summary",
        purpose: "What a change touched: files with +/− counts and one hunk worth seeing.",
        lookAt: "Counts right-aligned; the hunk is monospaced; Open diff opens the full viewer.",
        mentions: 3_702, value: 3,
        variants: [.init(name: "Files and hunk", lead: "a1506's change:", widget: ChiefWidget(
            id: "diff", title: "4 files · +86 −12", symbol: "plus.forwardslash.minus",
            blocks: [
                .table(ChiefWidgetTable(columns: ["File", "+", "−"], rows: [
                    ["hq_installed.py", "41", "6"], ["install-client.py", "22", "4"], ["test_hooks.py", "23", "2"],
                ], numeric: [1, 2])),
                .text(ChiefWidgetText("- cmd: ./hooks/title.sh\n+ cmd: $CLAUDE_PROJECT_DIR/hooks/title.sh", style: .mono)),
            ],
            actions: [openButton("Open diff", "4 files · +86 −12", target: "https://github.com/manaflow-ai/cmux/pull/75190/files",
                                    symbol: "plus.forwardslash.minus")]))])

    static let deadline = ChiefWidgetUseCase(
        id: "deadline", title: "Deadline",
        purpose: "Something expires; the time left is the headline.",
        lookAt: "The countdown is the biggest text; the action does the thing, not \"remind me\".",
        mentions: 382, value: 4,
        variants: [.init(name: "Countdown", lead: "This expires soon.", widget: ChiefWidget(
            id: "deadline", title: "Developer team invite", symbol: "hourglass", tone: .attention,
            blocks: [.metrics([ChiefWidgetMetric(id: "left", label: "Expires in", value: "26 h"),
                               ChiefWidgetMetric(id: "at", label: "At", value: "Dec 7, 01:38")])],
            actions: [openButton("Accept invite", "In your email", target: "https://appleid.apple.com", symbol: "envelope.open"),
                               quiet("later", "Remind me at 21:00", "remind me tonight", symbol: "bell")]))])

    static let schedule = ChiefWidgetUseCase(
        id: "schedule", title: "Schedule",
        purpose: "What Chief will do later, when, and how to change it.",
        lookAt: "Each run is a row with its time; repeating ones say how often.",
        mentions: 257, value: 4,
        variants: [.init(name: "Upcoming", lead: "Scheduled:", widget: ChiefWidget(
            id: "schedule", title: "Coming up", symbol: "calendar",
            blocks: [.timeline([
                ChiefWidgetTimelineItem(id: "1", time: "00:03", title: "Check the parity agent", detail: "Once", state: .next),
                ChiefWidgetTimelineItem(id: "2", time: "08:00", title: "Morning brief", detail: "Every day", state: .next),
                ChiefWidgetTimelineItem(id: "3", time: "Mon 09:00", title: "Merge sweep", detail: "Every week", state: .next),
            ])],
            actions: [quiet("add", "Add a task", "add a scheduled task", symbol: "plus")]))])

    static let modelPick = ChiefWidgetUseCase(
        id: "model-pick", title: "Model and effort",
        purpose: "Which model and effort agents use, as a pick and a slider.",
        lookAt: "Current model picked; effort slider at High; the cost line moves with it.",
        mentions: 1_484, value: 3,
        variants: [.init(name: "Pick and slider", lead: "Agents use:", widget: ChiefWidget(
            id: "model", title: "Agent model", symbol: "cpu",
            blocks: [
                .options(ChiefWidgetOptionGroup(id: "model", style: .segmented, options: [
                    option("big", "Largest"), option("mid", "Balanced"), option("small", "Fast"),
                ], picked: ["big"], recommended: "big")),
                .slider(ChiefWidgetSlider(id: "effort", label: "Effort", min: 1, max: 4, step: 1, value: 3, format: "High",
                                          minLabel: "Low", maxLabel: "Max")),
            ]))])

    static let video = ChiefWidgetUseCase(
        id: "video", title: "Video to watch",
        purpose: "A recording with its length and the moment to look at.",
        lookAt: "The play mark and length on the poster; the timestamp row jumps there.",
        mentions: 1_227, value: 3,
        variants: [.init(name: "Clip", lead: "a1470 recorded the chat fix.", widget: ChiefWidget(
            id: "video", title: "Chat scrolls to the new answer", symbol: "play.rectangle",
            blocks: [.images(ChiefWidgetImageGrid(columns: 1, items: [.init(id: "v", caption: "Recording", look: .dark, hue: 0.62,
                                                                            duration: "0:14")])),
                     .rows([ChiefWidgetRow(id: "t", symbol: "clock", title: "Look at 0:06", detail: "The new answer slides in")])]))])

    static let checklist = ChiefWidgetUseCase(
        id: "checklist", title: "Checklist",
        purpose: "A list of gaps with what is done, so progress is countable.",
        lookAt: "Done rows are quiet; critical ones lead; the count is in the title.",
        mentions: 786, value: 3,
        variants: [.init(name: "Gaps", lead: "Browser security parity:", widget: ChiefWidget(
            id: "gaps", title: "Security parity · 7 of 19", symbol: "checklist",
            blocks: [.progress([ChiefWidgetProgress(id: "p", label: "Done", fraction: 7.0 / 19.0)]),
                     .rows([
                        ChiefWidgetRow(id: "1", status: .danger, title: "Site isolation", detail: "Critical"),
                        ChiefWidgetRow(id: "2", status: .danger, title: "Safe browsing", detail: "Critical"),
                        ChiefWidgetRow(id: "3", status: .success, title: "Sandbox", detail: "Done"),
                     ])],
            actions: [openButton("Open all 19 gaps", "2 critical · 10 open · 7 done", target: "cmux://workspace/browser-parity", symbol: "checklist")]))])

    static let disk = ChiefWidgetUseCase(
        id: "disk", title: "Disk space",
        purpose: "A disk filling up, what fills it, and the safe cleanup.",
        lookAt: "The bar is red past 90%; the table says what is safe to delete.",
        mentions: 762, value: 3,
        variants: [.init(name: "Usage", lead: "mini-4's disk is almost full.", widget: ChiefWidget(
            id: "disk", title: "mini-4 disk", symbol: "internaldrive", tone: .danger,
            blocks: [.progress([ChiefWidgetProgress(id: "d", label: "Used", fraction: 0.98, detail: "8 GB free", tone: .danger)]),
                     .table(ChiefWidgetTable(columns: ["What", "Size"], rows: [["Old dev builds", "61 GB"], ["Build caches", "44 GB"]],
                                             numeric: [1]))],
            actions: [destroy("Delete 38 old dev builds", "delete the old dev builds", detail: "Frees 61 GB on mini-4")]))])

    static let digest = ChiefWidgetUseCase(
        id: "digest", title: "Morning brief",
        purpose: "The night's work in four numbers and the one thing to do first.",
        lookAt: "Four metrics in a row; one row says what needs the person first.",
        mentions: 102, value: 4,
        variants: [.init(name: "Brief", lead: "Good morning.", widget: ChiefWidget(
            id: "brief", title: "Overnight", symbol: "sun.horizon",
            blocks: [.metrics([ChiefWidgetMetric(id: "m", label: "Merged", value: "9"), ChiefWidgetMetric(id: "w", label: "Wait on you", value: "3"),
                               ChiefWidgetMetric(id: "f", label: "Failed", value: "1", deltaGood: false),
                               ChiefWidgetMetric(id: "c", label: "Spent", value: "$38")]),
                     .rows([ChiefWidgetRow(id: "first", status: .attention, title: "First: accept the team invite", detail: "Expires in 26 h")])],
            actions: [primary("Start with the invite", "show what waits on me", detail: "3 things wait on you · about 2 min", symbol: "sunrise")]))])

    static let connect = ChiefWidgetUseCase(
        id: "connect", title: "Connect a tool",
        purpose: "An agent wants a tool server; who it is, what it can do, who gets it.",
        lookAt: "Verified mark, the access line, and Connect; the scope is a pick with a default.",
        mentions: 405, value: 3,
        variants: [.init(name: "Connect", lead: "a1509 wants to connect a tool.", widget: ChiefWidget(
            id: "connect", title: "Issue tracker tools", subtitle: "Verified · read and write issues", symbol: "puzzlepiece.extension",
            blocks: [.options(ChiefWidgetOptionGroup(id: "scope", style: .segmented, options: [
                option("chat", "This chat"), option("chief", "Chief"), option("all", "Everywhere"),
            ], picked: ["chief"], recommended: "chief"))],
            actions: [quiet("no", "Not now", "cancel", symbol: "xmark"), primary("Connect for Chief", "connect the tool", symbol: "link")]))])

    static let issues = ChiefWidgetUseCase(
        id: "issues", title: "Issues",
        purpose: "A project's issues with owner and state, linked.",
        lookAt: "Identifier, title, owner initials; state as a dot, not a word.",
        mentions: 179, value: 3,
        variants: [.init(name: "List", lead: "The parity project:", widget: ChiefWidget(
            id: "issues", title: "Browser parity · 19 issues", symbol: "list.bullet.rectangle",
            blocks: [.rows([
                ChiefWidgetRow(id: "1", status: .attention, title: "CMUX-2523 Engine roll", detail: "a1507", value: "In progress"),
                ChiefWidgetRow(id: "2", status: .attention, title: "CMUX-2524 Safe browsing", detail: "a1509", value: "Blocked"),
                ChiefWidgetRow(id: "3", status: .success, title: "CMUX-2525 Sandbox", detail: "a1508", value: "Done"),
            ])],
            actions: [openButton("Open project", "19 issues · 3 agents on it", target: "cmux://workspace/browser-parity", symbol: "list.bullet.rectangle")]))])

    static let invite = ChiefWidgetUseCase(
        id: "invite", title: "Invite someone",
        purpose: "Add a person to the team with their role picked.",
        lookAt: "Name and role; Invite is the only button.",
        mentions: 285, value: 2,
        variants: [.init(name: "Invite", lead: "Invite Lucas?", widget: ChiefWidget(
            id: "invite", title: "Invite lucas@", symbol: "person.badge.plus",
            blocks: [.options(ChiefWidgetOptionGroup(id: "role", style: .segmented, options: [
                option("member", "Member"), option("admin", "Admin"),
            ], picked: ["member"], recommended: "member"))],
            actions: [primary("Invite lucas@ as member", "send the invite", symbol: "paperplane")]))])

    static let workspace = ChiefWidgetUseCase(
        id: "workspace", title: "Workspace done",
        purpose: "Confirms a workspace change (pinned, renamed) with Undo.",
        lookAt: "One line saying what changed; Undo is quiet.",
        mentions: 41, value: 2,
        variants: [.init(name: "Done", lead: "Done.", widget: ChiefWidget(
            id: "ws", title: "Pinned “Browser Security Parity”", symbol: "pin", tone: .success,
            actions: [quiet("undo", "Undo", "undo the pin", symbol: "arrow.uturn.backward"),
                               quiet("open", "Open workspace", "open the workspace", symbol: "arrow.up.right",
                                     target: "cmux://workspace/browser-parity")]))])
}
