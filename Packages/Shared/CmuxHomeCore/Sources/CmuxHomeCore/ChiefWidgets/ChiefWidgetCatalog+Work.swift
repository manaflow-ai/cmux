import Foundation

/// Ranks 7 to 17: builds, checks, numbers, sign-ins and settings.
extension ChiefWidgetCatalog {
    static let work: [ChiefWidgetUseCase] = [ciRun, moneyPick, devBuild, beforeAfter, nightly, perf, incident, secretRequest,
                                             settings, signIn, deploy]

    static let ciRun = ChiefWidgetUseCase(
        id: "ci-run", rank: 7, title: "CI run",
        purpose: "A pull request's checks at a glance: how many passed, the one red and why, rerun in place.",
        lookAt: "The count leads; only the failing check is a row; Rerun is the one action.",
        mentions: 6_916, value: 4, onPhone: true,
        variants: [.init(name: "Checks", lead: "#74358's checks finished.", widget: ChiefWidget(
            id: "ci", title: "#74358 · 98 of 99 checks passed", subtitle: "Cmd+Enter steers queued", symbol: "checklist",
            tone: .attention,
            blocks: [
                .progress([ChiefWidgetProgress(id: "checks", label: "Checks", fraction: 98.0 / 99.0, detail: "18 min")]),
                .rows([ChiefWidgetRow(id: "red", status: .danger, title: "Linux pool · swift test", detail: "Timed out after 30 min (flake?)",
                                      value: "Log")]),
            ],
            actions: [primary("Rerun failed", "rerun the failed check")]))])

    static let moneyPick = ChiefWidgetUseCase(
        id: "money-pick", rank: 8, title: "Money pick",
        purpose: "A spend choice with the price per day in each option and the cheaper default picked.",
        lookAt: "$/day is the biggest text in each tile; nothing is spent until the button is pressed.",
        mentions: 902, value: 5, onPhone: true,
        variants: [
            .init(name: "Tiles", lead: "Builds wait 40 min. More machines would cut that.", widget: ChiefWidget(
                id: "money-tiles", title: "Add build machines", symbol: "creditcard",
                blocks: [.options(ChiefWidgetOptionGroup(id: "pool", style: .tiles, options: [
                    option("spot", "Spot", "Can be taken back", value: "$9/day", symbol: "leaf"),
                    option("ondemand", "On-demand", "Always there", value: "$50/day", symbol: "bolt"),
                ], picked: ["spot"], recommended: "spot"))],
                actions: [quiet("none", "Not now", "no new spend"), primary("Add spot · $9/day", "add spot machines", touchID: true)],
                footnote: "Default picked: spot covers the queue at night.")),
            .init(name: "Budget slider", lead: "Builds wait 40 min. More machines would cut that.", widget: ChiefWidget(
                id: "money-slider", title: "Daily build budget", symbol: "creditcard",
                blocks: [
                    .slider(ChiefWidgetSlider(id: "budget", label: "Spend up to", min: 0, max: 60, step: 1, value: 9,
                                              format: "${v}/day", minLabel: "Slower", maxLabel: "Faster")),
                    .metrics([ChiefWidgetMetric(id: "wait", label: "Queue wait", value: "~12 min", delta: "−70%")]),
                ],
                actions: [primary("Set $9/day", "set the build budget", touchID: true)])),
        ])

    static let devBuild = ChiefWidgetUseCase(
        id: "dev-build", rank: 9, title: "Dev build to try",
        purpose: "A build of the change, one click to open, with what to try and what should be different.",
        lookAt: "One big Open button; the steps are two short rows; the tag is small.",
        mentions: 707, value: 5, onPhone: true,
        variants: [
            .init(name: "Try card", lead: "The dev build for #74358 is up.", widget: ChiefWidget(
                id: "build", title: "Try #74358", subtitle: "Cmd+Enter steers queued messages", symbol: "hammer",
                blocks: [.rows([
                    ChiefWidgetRow(id: "1", symbol: "1.circle", title: "Queue two messages in Chief"),
                    ChiefWidgetRow(id: "2", symbol: "2.circle", title: "Press Cmd+Enter on the second",
                                   detail: "It sends now, ahead of the first"),
                ])],
                actions: [primary("Open dev build", "open the dev build", symbol: "play.fill")],
                footnote: "Tag cmd-enter-steer · built 4 min ago")),
            .init(name: "Button only", lead: "The dev build for #74358 is up.", widget: ChiefWidget(
                id: "build-line", title: "#74358 dev build", subtitle: "Built 4 min ago", symbol: "hammer",
                actions: [primary("Open", "open the dev build", symbol: "play.fill")])),
        ])

    static let beforeAfter = ChiefWidgetUseCase(
        id: "before-after", rank: 10, title: "Before and after",
        purpose: "Screenshots that compare, in one grid: Before | After by Light | Dark.",
        lookAt: "Headers over the columns; each picture opens full size; nothing else on the card.",
        mentions: 3_351, value: 4, onPhone: true,
        variants: [.init(name: "Grid", lead: "Settings, before and after the cleanup.", widget: ChiefWidget(
            id: "shots", title: "Settings cleanup", symbol: "photo.on.rectangle",
            blocks: [.images(ChiefWidgetImageGrid(columns: 2, items: [
                .init(id: "bl", caption: "Light", look: .light, hue: 0.08),
                .init(id: "al", caption: "Light", look: .light, hue: 0.58),
                .init(id: "bd", caption: "Dark", look: .dark, hue: 0.08),
                .init(id: "ad", caption: "Dark", look: .dark, hue: 0.58),
            ], headers: ["Before", "After"]))],
            actions: [primary("Looks good", "the after shots look good")]))])

    static let nightly = ChiefWidgetUseCase(
        id: "nightly", rank: 11, title: "Nightly and release",
        purpose: "Where tonight's build is, from tree to update feed, as one timeline.",
        lookAt: "Done steps are quiet, the current one is bold, the failed one is red with its reason.",
        mentions: 3_023, value: 4,
        variants: [.init(name: "Timeline", lead: "Tonight's nightly:", widget: ChiefWidget(
            id: "nightly", title: "Nightly 2026-12-05", symbol: "moon.stars",
            blocks: [.timeline([
                ChiefWidgetTimelineItem(id: "1", time: "00:10", title: "Tree frozen", state: .done),
                ChiefWidgetTimelineItem(id: "2", time: "00:42", title: "Built and signed", state: .done),
                ChiefWidgetTimelineItem(id: "3", time: "00:51", title: "Smoke test", detail: "12 of 12 pass", state: .done),
                ChiefWidgetTimelineItem(id: "4", time: "now", title: "Publishing", state: .now),
            ])]))])

    static let perf = ChiefWidgetUseCase(
        id: "perf", rank: 12, title: "Before/after numbers",
        purpose: "A fix's measured effect: the number before, after, and the change, with a small trend.",
        lookAt: "Big numbers with green deltas; the sparkline shows the drop.",
        mentions: 2_974, value: 4,
        variants: [.init(name: "Metrics", lead: "The tab switch is faster.", widget: ChiefWidget(
            id: "perf", title: "Cmd-Tab switch", subtitle: "p95 over 200 switches", symbol: "speedometer",
            blocks: [.metrics([
                ChiefWidgetMetric(id: "p95", label: "p95", value: "6.6 ms", delta: "−57%", spark: [15.5, 15.1, 14.2, 9.8, 7.0, 6.6]),
                ChiefWidgetMetric(id: "cpu", label: "Idle wakes", value: "1.4/s", delta: "−58%", spark: [3.2, 3.1, 2.4, 1.8, 1.4]),
            ])]))])

    static let incident = ChiefWidgetUseCase(
        id: "incident", rank: 13, title: "Crash or hang",
        purpose: "A crash seen in the field: how often, since which build, who is on it.",
        lookAt: "Count and first build up top; the owner row; one action to see the stack.",
        mentions: 2_106, value: 4,
        variants: [.init(name: "Incident", lead: "A new crash showed up in the nightly.", widget: ChiefWidget(
            id: "crash", title: "Crash on closing a split", subtitle: "SIGSEGV in the layout tree", symbol: "exclamationmark.octagon",
            tone: .danger,
            blocks: [
                .metrics([ChiefWidgetMetric(id: "n", label: "Crashes", value: "37", delta: "+37", deltaGood: false),
                          ChiefWidgetMetric(id: "users", label: "People", value: "9"),
                          ChiefWidgetMetric(id: "since", label: "Since", value: "Dec 4")]),
                .rows([ChiefWidgetRow(id: "owner", symbol: "person.crop.circle", title: "a1193 is on it", detail: "Fix in review")]),
            ],
            actions: [primary("View stack", "show the stack trace")]))])

    static let secretRequest = ChiefWidgetUseCase(
        id: "secret-request", rank: 14, title: "Secret request",
        purpose: "An agent needs a key; the person types it into a private field the agent never sees.",
        lookAt: "Who asks and why; the field is masked; the key goes to the keychain, not the chat.",
        mentions: 2_073, value: 4,
        variants: [.init(name: "Card", lead: "a1509 needs a key to finish.", widget: ChiefWidget(
            id: "secret", title: "Lookup API key", subtitle: "a1509 · Safe browsing", symbol: "key",
            blocks: [.rows([
                ChiefWidgetRow(id: "use", symbol: "lock", title: "Stored in your keychain", detail: "Agents use it; no one reads it back"),
                ChiefWidgetRow(id: "scope", symbol: "person.crop.circle.badge.checkmark", title: "Only a1509 and Chief"),
            ])],
            actions: [quiet("no", "Not now", "skip the key"), primary("Add key…", "open the private key field", touchID: true)]))])

    static let settings = ChiefWidgetUseCase(
        id: "settings", rank: 15, title: "Settings toggles",
        purpose: "\"Turn X off\" answered with the switch itself, so the person sees and can flip it back.",
        lookAt: "The changed switch is already flipped; the shortcut shows beside it.",
        mentions: 2_009, value: 4,
        variants: [.init(name: "Toggles", lead: "Done: quick Chief is off.", widget: ChiefWidget(
            id: "settings", title: "Chief shortcuts", symbol: "switch.2",
            blocks: [.toggles([
                ChiefWidgetToggle(id: "quick", label: "Quick Chief", detail: "Cmd+I", on: false),
                ChiefWidgetToggle(id: "dock", label: "Chief dock", detail: "Cmd+Shift+I", on: true),
                ChiefWidgetToggle(id: "voice", label: "Push to talk", detail: "Fn", on: true),
            ])]))])

    static let signIn = ChiefWidgetUseCase(
        id: "sign-in", rank: 16, title: "Sign-in step",
        purpose: "A site needs a sign-in: which profile already has one, else one Touch ID tap.",
        lookAt: "The found sign-ins are rows; the button is Touch ID, not a password field.",
        mentions: 1_539, value: 4,
        variants: [.init(name: "Card", lead: "Linear needs a sign-in.", widget: ChiefWidget(
            id: "signin", title: "Sign in to linear.app", subtitle: "a1509 needs it to update issues", symbol: "person.badge.key",
            blocks: [.rows([
                ChiefWidgetRow(id: "p1", status: .success, symbol: "safari", title: "Default profile", detail: "Signed in", value: "Use"),
                ChiefWidgetRow(id: "p2", symbol: "globe", title: "Work profile", detail: "Not signed in"),
            ])],
            actions: [primary("Use passkey", "sign in with the passkey", symbol: "touchid", touchID: true)]))])

    static let deploy = ChiefWidgetUseCase(
        id: "deploy", rank: 17, title: "Deploy",
        purpose: "Staging passed; promote to production with the checks that passed listed.",
        lookAt: "Staging checks are green rows; Promote is the one primary action, with Touch ID.",
        mentions: 1_288, value: 4,
        variants: [.init(name: "Promote", lead: "Staging is green.", widget: ChiefWidget(
            id: "deploy", title: "Promote web to production", subtitle: "Commit 9d589a1 · staging 22 min", symbol: "arrow.up.forward.app",
            blocks: [.rows([
                ChiefWidgetRow(id: "s1", status: .success, title: "Staging health", value: "200 OK"),
                ChiefWidgetRow(id: "s2", status: .success, title: "Database migration", value: "rehearsed"),
                ChiefWidgetRow(id: "s3", status: .success, title: "Error rate", value: "0.02%"),
            ])],
            actions: [quiet("hold", "Hold", "hold the deploy"), primary("Promote", "promote to production", touchID: true)]))])
}
