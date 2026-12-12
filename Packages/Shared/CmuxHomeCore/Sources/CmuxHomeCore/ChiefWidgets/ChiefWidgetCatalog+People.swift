import Foundation

/// Moments that reach people and the outside: a message to send, meeting action items, crash rates, release
/// notes, a permission only the person can grant, user feedback, a sign-in found in another browser, a
/// phone build for testers, a web preview and a pull request comment. Each one came up in Chief's chat
/// (Oct 7 to Dec 5, 2026); the mentions count the messages that match its pattern.
extension ChiefWidgetCatalog {
    static let people: [ChiefWidgetUseCase] = [outgoingDraft, actionItems, crashRates, releaseNotes, permissionGrant, feedback,
                                               cookieImport, phoneBeta, previewLink, prComment]

    // "add to 1password and tell leo via slack", "Send the tweet to Chief now".
    static let outgoingDraft = ChiefWidgetUseCase(
        id: "outgoing-draft", title: "Message to send",
        purpose: "A message Chief drafted for someone else: who, where, the words, sent only when the person says so.",
        lookAt: "The draft is the body text; the recipient and channel are one row; Send names them.",
        mentions: 318, value: 5,
        variants: [
            .init(name: "Draft", lead: "Draft for Leo:", widget: ChiefWidget(
                id: "draft", title: "To Leo · team chat", subtitle: "#cmux-next", symbol: "bubble.left.and.text.bubble.right",
                blocks: [
                    .text(ChiefWidgetText("The build key is in the shared vault under \"Build signing\". It replaces the old one; "
                                          + "the old one stops working Friday.", style: .body)),
                    .rows([ChiefWidgetRow(id: "att", symbol: "lock", title: "No key in the message", detail: "Only where to find it")]),
                ],
                actions: [primary("Send to Leo", "send it", detail: "#cmux-next · as you", symbol: "paperplane"),
                          quiet("edit", "Edit", "edit the draft", symbol: "pencil")])),
            .init(name: "Post", lead: "A post for the launch:", widget: ChiefWidget(
                id: "post", title: "Launch post", subtitle: "Your account · 212 of 280", symbol: "megaphone",
                blocks: [
                    .text(ChiefWidgetText("cmux now runs your agents on a Cloud machine with one click, and moves them back "
                                          + "when you are done.", style: .body)),
                    .images(ChiefWidgetImageGrid(columns: 1, items: [.init(id: "clip", caption: "Demo", look: .dark, hue: 0.6,
                                                                            duration: "0:21")])),
                ],
                actions: [primary("Post now", "post it", detail: "Or it goes out at 09:00 tomorrow", symbol: "paperplane"),
                          quiet("later", "Post at 09:00", "post it tomorrow at 9", symbol: "clock")])),
        ])

    // "what action items are there" (a meeting transcript).
    static let actionItems = ChiefWidgetUseCase(
        id: "action-items", title: "Meeting action items",
        purpose: "A meeting's action items, each with its owner, and the ones Chief can start ticked.",
        lookAt: "Owner per item; the ones agents can do are pre-ticked; the button says how many start.",
        mentions: 275, value: 4,
        variants: [.init(name: "Items", lead: "4 action items from the call.", widget: ChiefWidget(
            id: "items", title: "Action items · Dec 5 call", symbol: "list.clipboard",
            blocks: [.options(ChiefWidgetOptionGroup(id: "items", mode: .many, options: [
                option("1", "Ship the hover card fix", "Agent can do it"),
                option("2", "Price page copy", "Agent can do it"),
                option("3", "Call the design partner", "You"),
                option("4", "Decide the phone beta date", "You and Leo"),
            ], picked: ["1", "2"]))],
            actions: [primary("Start agents on 2 items", "start agents on the picked items", detail: "The other 2 go to Needs you",
                              symbol: "play.fill")]))])

    // "find crashes of cmux NEXT ... more often in macOS 26.6 than in 27.0".
    static let crashRates = ChiefWidgetUseCase(
        id: "crash-rates", title: "Crash rate by version",
        purpose: "Crash rates split by OS and build, so \"is it worse on X\" is answered with a table.",
        lookAt: "The worst row is the only colored number; the trend is the spark.",
        mentions: 263, value: 4,
        variants: [.init(name: "Table", lead: "Crashes per 1,000 sessions, last 7 days:", widget: ChiefWidget(
            id: "crash-rates", title: "Crash rate by macOS", symbol: "chart.bar.xaxis",
            blocks: [
                .metrics([ChiefWidgetMetric(id: "all", label: "All", value: "3.1", delta: "+0.8", deltaGood: false,
                                            spark: [2.2, 2.3, 2.4, 2.9, 3.1])]),
                .table(ChiefWidgetTable(columns: ["macOS", "Sessions", "Rate"], rows: [
                    ["26.6", "41,200", "5.4"], ["27.0", "18,900", "1.2"], ["26.5", "6,100", "1.9"],
                ], numeric: [1, 2])),
            ],
            actions: [primary("Start an agent on 26.6", "start an agent on the 26.6 crashes", detail: "Top crash: 61% of 26.6 crashes",
                              symbol: "play.fill")]))])

    // "make more variations of changelog".
    static let releaseNotes = ChiefWidgetUseCase(
        id: "release-notes", title: "Release notes",
        purpose: "Tonight's notes drafted from what merged, each line on or off before it ships.",
        lookAt: "Each highlight is a switch; the count of lines is in the button.",
        mentions: 210, value: 4,
        variants: [.init(name: "Highlights", lead: "Draft notes for tonight's nightly:", widget: ChiefWidget(
            id: "notes", title: "What's new · nightly Dec 6", symbol: "sparkles",
            blocks: [.toggles([
                ChiefWidgetToggle(id: "1", label: "Hover cards fade between tabs", detail: "UI", on: true),
                ChiefWidgetToggle(id: "2", label: "Cmd+Enter sends a queued message now", detail: "Chief", on: true),
                ChiefWidgetToggle(id: "3", label: "Faster tab switching (−57%)", detail: "Speed", on: true),
                ChiefWidgetToggle(id: "4", label: "Build script cleanup", detail: "Internal", on: false),
            ])],
            actions: [primary("Publish 3 highlights", "publish the notes", detail: "Shows in the update card tonight",
                              symbol: "paperplane")]))])

    // "how is computer use and screen recording stuff going", "Screen Recording is not granted".
    static let permissionGrant = ChiefWidgetUseCase(
        id: "permission-grant", title: "Permission only you can grant",
        purpose: "A system permission an agent needs: which, why, and the exact switch to turn on.",
        lookAt: "What it unlocks is a row; the button opens the right settings pane, not a how-to.",
        mentions: 142, value: 4,
        variants: [.init(name: "Grant", lead: "a1470 needs a permission to record.", widget: ChiefWidget(
            id: "grant", title: "Screen recording", subtitle: "For cmux on this Mac", symbol: "rectangle.dashed.badge.record",
            tone: .attention,
            blocks: [.rows([
                ChiefWidgetRow(id: "why", symbol: "video", title: "Lets agents record proof clips"),
                ChiefWidgetRow(id: "who", symbol: "person.crop.circle", title: "Asked by a1470", detail: "Chat scroll fix"),
            ])],
            actions: [openButton("Open Privacy settings", "Turn on cmux under Screen Recording",
                           target: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
                           symbol: "gearshape"),
                      quiet("no", "Not now", "skip it", symbol: "xmark")]))])

    // "address all feedback".
    static let feedback = ChiefWidgetUseCase(
        id: "feedback", title: "User feedback",
        purpose: "Feedback grouped into themes with counts, so the person picks what agents work on.",
        lookAt: "Themes with counts as chips to pick; the default picks the top two.",
        mentions: 111, value: 4,
        variants: [.init(name: "Themes", lead: "41 pieces of feedback this week.", widget: ChiefWidget(
            id: "feedback", title: "Feedback themes", subtitle: "41 this week", symbol: "text.bubble",
            blocks: [.options(ChiefWidgetOptionGroup(id: "themes", mode: .many, options: [
                option("1", "Hover cards too slow", value: "14"),
                option("2", "Tabs lose titles after restart", value: "9"),
                option("3", "Want vertical tabs", value: "7"),
                option("4", "Font looks blurry", value: "4"),
            ], picked: ["1", "2"]))],
            actions: [primary("Start agents on 2 themes", "start agents on the picked themes", detail: "23 people get a reply when fixed",
                              symbol: "play.fill")]))])

    // "check all my browser profiles before asking me to enter the codes".
    static let cookieImport = ChiefWidgetUseCase(
        id: "cookie-import", title: "Sign-in found elsewhere",
        purpose: "A site needs a sign-in that another browser on this Mac already has; one Allow brings it in.",
        lookAt: "Where the sign-in was found; only that one site; Allow is the one button.",
        mentions: 81, value: 4,
        variants: [.init(name: "Import", lead: "Your other browser is signed in to the tracker.", widget: ChiefWidget(
            id: "import", title: "Use your sign-in for linear.app", subtitle: "Found in your other browser · Work profile",
            symbol: "person.badge.key",
            blocks: [.rows([
                ChiefWidgetRow(id: "only", symbol: "lock", title: "Only linear.app", detail: "No other site, no passwords"),
                ChiefWidgetRow(id: "why", symbol: "person.crop.circle", title: "a1509 needs it to update issues"),
            ])],
            actions: [primary("Allow for linear.app", "import the sign-in", detail: "One time · you can remove it in Settings",
                              risk: .secret),
                      quiet("no", "Not now", "skip it", symbol: "xmark")]))])

    // "invite ... to every testflight", "a builder that keeps churning out new testflight builds".
    static let phoneBeta = ChiefWidgetUseCase(
        id: "phone-beta", title: "Phone beta build",
        purpose: "A phone build for testers: number, what is in it, and who gets it.",
        lookAt: "Build number big; the groups are chips with the default picked; Send names who.",
        mentions: 78, value: 3,
        variants: [.init(name: "Send", lead: "Phone build 412 is processed.", widget: ChiefWidget(
            id: "beta", title: "cmux for iPhone · build 412", subtitle: "9 changes since 405", symbol: "iphone",
            blocks: [.rows([ChiefWidgetRow(id: "who", title: "Send to", choice: ChiefWidgetOptionGroup(
                id: "groups", mode: .many, style: .chips, options: [option("team", "Team"), option("founders", "Founders")],
                picked: ["team"], recommended: "team"))])],
            actions: [primary("Send to Team", "send the build to the team", detail: "14 testers · they get a notification",
                              symbol: "paperplane")]))])

    // "make sure to ship cmux.com/next so i can actually see it".
    static let previewLink = ChiefWidgetUseCase(
        id: "preview-link", title: "Web preview",
        purpose: "A web change's preview, with the page to look at, before it goes live.",
        lookAt: "The page and its preview picture; Open preview is the big button; Ship is quiet.",
        mentions: 25, value: 4,
        variants: [.init(name: "Preview", lead: "The new pricing page is up on a preview.", widget: ChiefWidget(
            id: "preview", title: "cmux.com/pricing", subtitle: "Preview of #75480", symbol: "safari",
            blocks: [.images(ChiefWidgetImageGrid(columns: 1, items: [.init(id: "p", caption: "Preview", hue: 0.33)]))],
            actions: [openButton("Open preview", "pricing · #75480 · built 2 min ago", target: "https://cmux.com/pricing", symbol: "safari"),
                      quiet("ship", "Ship it", "ship it", symbol: "arrow.up.forward.app")]))])

    // "reviewer said ...", "left a comment".
    static let prComment = ChiefWidgetUseCase(
        id: "pr-comment", title: "Reply to a review comment",
        purpose: "A reviewer's comment and Chief's drafted answer or fix, side by side, one send.",
        lookAt: "The comment is quoted; the reply is a pick between fix and answer, fix by default.",
        mentions: 21, value: 3,
        variants: [.init(name: "Reply", lead: "Aziz commented on #75522.", widget: ChiefWidget(
            id: "comment", title: "On ChiefWidgetCard.swift:61", subtitle: "#75522 · Aziz", symbol: "text.bubble",
            blocks: [
                .text(ChiefWidgetText("Could the main button use the system glass style instead of a custom fill?")),
                .options(ChiefWidgetOptionGroup(id: "how", style: .segmented, options: [
                    option("fix", "Fix it"), option("answer", "Answer only"),
                ], picked: ["fix"], recommended: "fix")),
            ],
            actions: [primary("Push the fix and reply", "fix and reply", detail: "Uses the system style · replies with the commit",
                              symbol: "arrowshape.turn.up.left")]))])
}
