#if DEBUG || CMUX_BENCH_HOOKS
public import AppKit
import CmuxHomeCore
import CmuxHomeRender
import CmuxAgentQuestion
import Foundation
#if DEBUG
public import MessagesLabHome
#endif
public import CmuxNextDesign

/// DEBUG ONLY. A fixture for screenshots and dogfood: the real
/// `HomeNativeTranscriptView` (MessagesLab's code) over a
/// `HomeStore` over CmuxHomeCore's mock owner, showing its first (chief)
/// conversation. Compiled out of Release.
@MainActor
public final class HomeNativeFixture {
    public let container = NSView()
    /// With `compose`, the Home split's chat column the transcript sits in, under its compose button.
    private let column: HomeChatColumnView?
    /// The view the transcript fills: the container, or with `compose` the chat column's content.
    private var host: NSView { column?.content ?? container }
    /// The fixture tab's title.
    public static var title: String { HomeStrings.conversations }
    /// No latency; the Chief types for 1.5 s before it answers (the typing
    /// indicator shows, as in MessagesLab's script).
    private let source = MockHomeSource(options: .init(chiefHistory: 300, latency: .zero, replyDelay: .milliseconds(1500)))
    private let store: HomeStore
    private var view: HomeNativeTranscriptView?
    /// Each transcript this fixture shows (the one shown now too), once its `onStartAgent` is set: the fixture page and
    /// the Agent Messages Playground hand it the pill menu's registered Start now row (HomeChiefHomes's `startsOwnAgents`).
    public var onShow: ((HomeNativeTranscriptView) -> Void)? {
        didSet { if let view { onShow?(view) } }
    }
    /// The shown conversation and its Chief (set once the view shows).
    private var shown: (conversation: ConversationID, chief: ParticipantID)?
    /// The Chief's streamed turn (`debugStream`) and its last draft seq.
    private var streamTurn: IdempotencyKey?
    private var streamSeq: UInt64 = 0
    /// The Chief reply key of the last `debugAgentMessages` run (its fold's anchor), and whether it was the notes run.
    private var lastAgentRun: (turn: IdempotencyKey, notes: Bool)?
    /// When the last `debugAgentMessages` run started (its steps keep their times as it grows).
    private var agentRunStart = Date()
    private var approvalDecider: HomeFixtureApprovalDecider?
    // task-owner: one fixture post; cancelled when the fixture closes or is replaced.
    private var approvalPost: Task<Void, Never>?
    // task-owner: kept and cancelled in `close()`
    private var loading: Task<Void, Never>?

    /// With `attachments`, the conversation also gets a photo, a video and a
    /// PDF from me (prepared and sent through the store like a drop).
    private let attachments: Bool
    /// With `cards`, the Chief also posts its three cards (cmux issue 25830): a live browser card with a
    /// screenshot, a reply with next-step chips (one already chosen) and a Secure Store sign-in card.
    private let cards: Bool
    /// The app's made-ahead file picker for the fixture's "+"; nil opens none.
    private let openPanel: MadeAheadOpenPanel?

    #if DEBUG
    /// DEBUG Agent Messages Playground: the header style, folds open, and the team chat (nil: not a playground).
    private var playground: (style: HomeAgentFoldStyle, expanded: Bool, team: Bool)?
    /// The playground's click on an agent's pill (the agent's id and its row's message id).
    var onPill: (@MainActor @Sendable (String, String) -> Void)?

    /// The Agent Messages Playground's fixture: it shows `playground`'s header style, folds and chat, with the
    /// playground's run, once it loads (``debugPlayground(style:expanded:team:)`` changes them later).
    public convenience init(playground: (style: HomeAgentFoldStyle, expanded: Bool, team: Bool)) {
        self.init()
        self.playground = playground
    }
    #endif

    /// With `compose`, the transcript sits in the Home split's chat column (`HomeChatColumnView`) under its
    /// round compose button, as in the real Home tab (captures of what floats over the chat's top-left).
    public init(attachments: Bool = false, cards: Bool = false, openPanel: MadeAheadOpenPanel? = nil, compose: Bool = false) {
        column = compose ? HomeChatColumnView(content: NSView(), compose: HomeChatComposeButton(label: HomeConversationStrings.newMessage)) : nil
        self.attachments = attachments
        self.cards = cards
        self.openPanel = openPanel
        store = HomeStore(source: source)
        if let column {
            column.autoresizingMask = [.width, .height]
            column.showsCompose = true
            container.addSubview(column)
        }
        store.start()
        loading = Task { [weak self] in await self?.load() }
    }

    /// Stops the store and the binding (the fixture tab closed).
    public func close() {
        loading?.cancel()
        approvalPost?.cancel()
        view?.stop()
        store.stop()
    }

    private func load() async {
        let chief = await source.chief.id
        guard let inbox = try? await source.inbox(), !Task.isCancelled,
              let id = (inbox.conversations.first { $0.participants.contains { $0.id == chief } && $0.participants.count == 2 }
                  ?? inbox.conversations.first)?.id else { return }
        await show(id, chief: chief, me: inbox.me.id)
        if attachments { await addAttachments(in: id) }
        if cards { await addCards(in: id, chief: chief, me: inbox.me.id) }
        #if DEBUG
        if let playground {
            view?.transcript.debugSetAgentFoldStyle(playground.style, onPill: onPill)
            _ = postAgentRun(Self.agentPlayground, notes: false, team: playground.team, step: 0, expanded: playground.expanded)
        }
        #endif
    }

    /// Shows conversation `id` in the container, in place of the one shown.
    private func show(_ id: ConversationID, chief: ParticipantID, me: ParticipantID) async {
        view?.stop()
        view?.removeFromSuperview()
        let view = HomeNativeTranscriptView(store: store, conversation: id, me: me, openPanel: openPanel)
        view.frame = host.bounds
        view.autoresizingMask = [.width, .height]
        host.addSubview(view)
        // Start now on a queued agent: the mock Chief starts it at once (its session shows, so it says Working).
        let store = store
        view.onStartAgent = { peer in store.agentsStarted([peer]); return true }
        onShow?(view)
        self.view = view
        shown = (id, chief)
        await view.binding.opened()
    }

    /// Shows the mock's team chat (the Chief and two teammates: the Chief's avatar and name draw there),
    /// or with `team` false the Chief's own chat; nil when the mock has none.
    private func showChat(team: Bool) async -> (conversation: ConversationID, chief: ParticipantID)? {
        guard let shown, let inbox = try? await source.inbox(),
              let chat = inbox.conversations.first(where: { conversation in
                  conversation.participants.contains { $0.id == shown.chief } && (conversation.participants.count > 2) == team
              })
        else { return nil }
        if chat.id != shown.conversation { await show(chat.id, chief: shown.chief, me: inbox.me.id) }
        return self.shown
    }

    /// True when `view` is this fixture's transcript.
    public func shows(_ view: HomeNativeTranscriptView) -> Bool { self.view === view }

    /// Streams `text` as the Chief's running reply, the whole reply so far (an owner's fresh draft item);
    /// `done` ends the turn and posts `text` as the Chief's message. False before the conversation shows.
    public func debugStream(_ text: String, done: Bool) -> Bool {
        guard let shown else { return false }
        let turn = streamTurn ?? .make()
        streamTurn = done ? nil : turn
        streamSeq += 1
        let update = HomeDraftUpdate(conversation: shown.conversation, participant: shown.chief, turn: turn, segment: 0,
                                     seq: streamSeq, isTalk: true, text: text, fresh: true, done: done)
        let source = self.source
        // task-owner: one owner event, ends when the mock source has published it
        Task {
            await source.streamDraft(update)
            if done { await source.receive(text, from: shown.chief, in: shown.conversation) }
        }
        return true
    }

    /// The Chief's cards as the reference screenshots show them (Chief chat, 2026-10-26).
    private func addCards(in id: ConversationID, chief: ParticipantID, me: ParticipantID) async {
        // The browser card's screenshot: an attachment record of the conversation, as the Chief uploads it.
        var image: ChiefCard.Image?
        if let photo = try? await HomeFixtureMedia.make().first,
           let prepared = try? await store.prepareAttachment(fileURL: photo, keepLocation: false),
           let ref = try? await source.upload(AttachmentUpload(conversation: id, fileURL: prepared.fileURL, ref: prepared.ref,
                                                               previewURL: prepared.previewURL)) {
            image = ChiefCard.Image(hash: ref.hash, mimeType: ref.mimeType, byteCount: ref.byteCount, width: ref.width, height: ref.height)
        }
        guard !Task.isCancelled else { return }
        let posts: [(ParticipantID, [MessagePart])] = [
            (me, [.text("then reply to junbeom or something")]),
            (chief, [.card(.browser(step: "Returning to LinkedIn Messaging", live: true, target: "browser:right",
                                    url: "https://www.linkedin.com/messaging/", image: image))]),
            (chief, [.text("Also done since you asked: the apology replies to Jeff and daval.ai are sent and verified. "
                           + "The Jun Beom Lee LinkedIn reply for Wed Oct 28 at 10 AM is in progress."),
                     .card(.nextSteps(["Try sending the Kernel update again", "Check the Nov 4 event thread"]))]),
            (chief, [.card(.signIn(site: "linkedin.com", url: "https://www.linkedin.com/login"))]),
            (me, [.text("Check the Nov 4 event thread")]),
        ]
        for (author, parts) in posts { await source.post(parts, from: author, in: id, key: .make()) }
    }

    /// The fixture's own `debug.home.drive` actions (nil: not one of them). `feed_row` shows one Feed
    /// notice (``HomeFeedRow``, `source`/`title`; default "cmux updated to nightly 4295228") in the
    /// shown conversation, as the app does for the default Chief.
    public func debugDrive(_ action: String, _ params: [String: String]) -> [String: String]? {
        #if DEBUG
        if action == "hover_media" { return ["ok": String(view?.transcript.debugHoverMedia(Int(params["index"] ?? "0") ?? 0) ?? false)] }
        #endif
        if action == "fixture_media" {
            // {mine, missing: "true" | "false"}: the Chief's PNG and two poster-less MP4s, my wide picture, a missing one.
            return ["ok": String(debugChiefMedia(mine: params["mine"] != "false", missing: params["missing"] != "false"))]
        }
        guard action == "feed_row" else { return nil }
        guard let shown else { return ["ok": "false", "error": "the fixture conversation is not shown yet"] }
        store.setFeedRows([HomeFeedRow(id: "debug-feed-row", source: params["source"] ?? "cmux",
                                       title: params["title"] ?? "cmux updated to nightly 4295228", url: nil, date: Date())],
                          in: shown.conversation)
        return ["ok": "true"]
    }

    /// Posts one mock permission through the real Home store and renderer. It can only use
    /// this fixture's mock decider; a socket call cannot send a permission response.
    /// `result` is what a later native pointer click receives: answered, refused or expired.
    public func debugApproval(result: String) -> Bool {
        guard let shown, let decision = HomeFixtureApprovalDecider.result(result) else { return false }
        approvalPost?.cancel()
        let decider = HomeFixtureApprovalDecider(decision)
        approvalDecider = decider
        view?.approvals = decider
        // This isolated fixture's decider only updates mock state, never acpmux.
        view?.isPersonApprovalEvent = { _ in true }
        let permission = "fixture-" + UUID().uuidString
        let snapshot = #"{"toolCall":{"title":"Bash","rawInput":{"command":"printf 'Hello from the subagent'"}},"options":[{"optionId":"yes","kind":"allow_once"},{"optionId":"no","kind":"reject_once"}]}"#
        let question = AgentQuestion(id: permission,
                                     source: .init(harness: .chief, session: "local/fixture-subagent", permission: permission),
                                     items: [.init(id: "approval:" + String(repeating: "a", count: 64), prompt: "a1: Bash",
                                                   options: [.init(id: "allow", label: "Allow once", preview: .init(text: snapshot)),
                                                             .init(id: "deny", label: "Deny")], allowsOther: false)])
        let source = self.source
        approvalPost = Task {
            await source.setOwner(.local, in: shown.conversation)
            guard !Task.isCancelled else { return }
            await source.post([.question(question)], from: shown.chief, in: shown.conversation, key: IdempotencyKey(permission))
        }
        return true
    }

    /// The mock decider's actual calls, for a real-pointer capture's oracle. Reading sends nothing.
    public var debugApprovalAttempts: [Bool] { approvalDecider?.attempts ?? [] }

    /// Foundation-compatible wire data, confined to this mock fixture. Reading sends nothing.
    public func debugApprovalState() -> [String: Any] {
        guard let view, let window = view.window else { return ["error": "no mock Home fixture is shown"] }
        let cards: [[String: Any]] = view.debugApprovalCards().map { card in
            ["id": card.id, "text": card.text, "pending": card.pending, "busy": card.busy, "ended": card.ended,
             "allow": HomeNativeTranscriptView.debugBox(card.allow), "deny": HomeNativeTranscriptView.debugBox(card.deny)]
        }
        return ["ok": !cards.isEmpty, "mock": true, "cards": cards,
                "attempts": debugApprovalAttempts.map { $0 ? "allow" : "deny" },
                "windowHeight": Double(window.frame.height), "scale": Double(window.backingScaleFactor)]
    }

    /// The mock's people `debug.home.drive` `presence` shows by default (made-up fixture people).
    public static let presencePeople = ["user_austin", "user_aziz", "user_leo"]

    /// Shows `people` (participant ids) as having the conversation open, as the owner's presence
    /// frame, and `typing` (one of them) typing; an empty list is nobody. False before the
    /// conversation shows.
    public func debugPresence(_ people: [String], typing: String?) -> Bool {
        guard let shown else { return false }
        let source = self.source
        // task-owner: one owner event each, ends when the mock source has published them
        let conversation = shown.conversation, viewing = Set(people.map { ParticipantID($0) })
        Task { () async -> Void in
            await source.showPresence(viewing, in: conversation)
            if let typing { await source.showTyping(ParticipantID(typing), in: conversation, on: true) }
        }
        return true
    }

    /// The Chief's media message as it sent it in the real chat (2026-11-16, msg 36844): words, a wide PNG and two
    /// MP4s with no poster and no pixel size (the Chief's `send` stores neither); then, with `mine`, a wide picture of
    /// mine (2256 x 454) and, with `missing`, a picture whose bytes the owner does not have (its preview cannot be had:
    /// a file card after HomeMedia's tries). For Before/After captures of the media layout. False before it shows.
    public func debugChiefMedia(mine: Bool, missing: Bool) -> Bool {
        guard let shown else { return false }
        let source = self.source
        // task-owner: a few mock uploads and posts; ends when they are published
        Task {
            guard let files = try? await HomeFixtureMedia.chiefMedia() else { return }
            func upload(_ url: URL, mime: String, width: Int?, height: Int?) async -> AttachmentRef? {
                guard let (hash, count) = await HomeFixtureMedia.digest(url) else { return nil }
                let ref = AttachmentRef(hash: hash, name: url.lastPathComponent, mimeType: mime, byteCount: count, width: width, height: height)
                return try? await source.upload(AttachmentUpload(conversation: shown.conversation, fileURL: url, ref: ref, progress: { _ in }))
            }
            var parts: [MessagePart] = [.text("Mouseup fade 100%: frames 2 and 3, before (left) and after (right).")]
            if let ref = await upload(files.shot, mime: "image/png", width: 1760, height: 880) { parts.append(.attachment(ref)) }
            for video in files.videos {
                if let ref = await upload(video, mime: "video/mp4", width: nil, height: nil) { parts.append(.attachment(ref)) }
            }
            _ = await source.post(parts, from: shown.chief, in: shown.conversation, key: .make())
            let me = await source.me.id
            if mine, let ref = await upload(files.wide, mime: "image/png", width: 2256, height: 454) {
                _ = await source.post([.attachment(ref), .text("we should get rid of the prompt to switch to chrome")],
                                      from: me, in: shown.conversation, key: .make())
            }
            if missing {
                let gone = AttachmentRef(hash: String(repeating: "0", count: 64), name: "Screenshot that was never uploaded.png",
                                         mimeType: "image/png", byteCount: 107_824, width: 2256, height: 454)
                _ = await source.post([.attachment(gone)], from: me, in: shown.conversation, key: .make())
            }
        }
        return true
    }

    /// Holds the fixture's activity state for matching light/dark captures.
    /// No agent runs and no timer is installed; closing the fixture stops its store.
    public func debugTyping(_ on: Bool) -> Bool {
        guard let shown else { return false }
        let source = self.source
        // task-owner: one mock event, finishes after it is published
        Task { await source.typing(shown.chief, in: shown.conversation, on: on) }
        return true
    }

    /// Shows the Chief working, as a running turn's owner does: its typing bubble and the status line
    /// above it, made of each of `steps` in turn ("Reading", then "Starting agents"), the last begun
    /// `elapsed` seconds ago. False before the conversation shows.
    public func debugLive(_ steps: [String], elapsed: TimeInterval) -> Bool {
        guard let shown, !steps.isEmpty else { return false }
        let source = self.source
        let run = "debug-live-\(UUID().uuidString)"
        let start = Date().addingTimeInterval(-elapsed)
        // task-owner: one mock event per step, ends when the mock source has published them
        Task {
            await source.typing(shown.chief, in: shown.conversation, on: true)
            for (index, line) in steps.enumerated() {
                let since = start.addingTimeInterval(Double(index - steps.count + 1))
                let frame = HomeLiveActivityFrame(conversation: shown.conversation, author: shown.chief, run: run,
                                                  activity: HomeLiveActivity(line: line, since: since))
                await source.streamLive(.activity(frame))
            }
        }
        return true
    }

    /// Shows the Chief's messages to its agents and their reports as a real run brings them: my
    /// question, the Chief's reply, then one run with five messages to agents and one report, which
    /// Home folds into one row under the reply (a click expands it). False before the conversation shows.
    /// With `notes`, the run is instead five agents that stopped with no report (their session
    /// Disconnected, the Chief producer's note) and one real report.
    /// With `open`, nothing is posted: the agents row of the last such run (its stopped agents are in it
    /// too) opens or closes, as a click on it does.
    /// With `group`, the run goes to the mock's group with the Chief and two teammates (shown first).
    /// With `pill`, nothing is posted: agent `pill`'s pill is clicked (its workspace opens through the host;
    /// Home never splits).
    /// With `step` N, the run brings only its first N messages: step 1 posts the question, the reply and
    /// one message; each next step adds one, as a live run does (0: all at once).
    /// With `queued`, the run is one working agent and three told while the Chief's cap was full (queued, with no
    /// session or workspace yet; user 2026-11-07, msg 23835).
    /// With `ago` S, the run began S seconds ago, so its working agents' pills show how long they have worked; each
    /// agent's session began 2, 3, 4… minutes after it (as the Chief's lanes say), and its pill counts from there.
    public func debugAgentMessages(notes: Bool = false, open: Bool = false, group: Bool = false, step: Int = 0, pill: String? = nil,
                                   queued: Bool = false, ago: TimeInterval = 0) -> Bool {
        guard let shown else { return false }
        if let pill {
            guard let view else { return false }
            // As a click on it: over its drawn pill when it shows. The pill's frame is MessagesLab's DEBUG-only
            // hit test; a CMUX_BENCH_HOOKS release build opens the agent without a point.
            #if DEBUG
            view.openAgent(pill, at: view.transcript.debugAgentPillFrame(pill).map { view.convert($0, from: nil) })
            #else
            view.openAgent(pill, at: nil)
            #endif
            return true
        }
        if open {
            guard let last = lastAgentRun else { return false }
            let group = HomeAgentMessageRow.groupID(author: shown.chief, anchor: last.turn)
            store.toggleAgentMessages(group, in: shown.conversation)
            return true
        }
        if queued { return postAgentRun(Self.agentQueue, notes: false, team: group ? true : nil, step: 0, queued: true, ago: ago) }
        return postAgentRun(notes ? Self.agentNotes : Self.agentMessages, notes: notes, team: group ? true : nil, step: step, ago: ago)
    }

    /// Posts my question, the Chief's reply and a run of `all` (its first `step` messages; 0: all), in the
    /// team chat (`team` true), the Chief's own chat (false) or the one shown (nil); then with `expanded`
    /// opens or closes every fold of the run. False before the conversation shows.
    private func postAgentRun(_ all: [(peer: String, outgoing: Bool, text: String)], notes: Bool, team: Bool?, step: Int,
                              expanded: Bool? = nil, queued: Bool = false, ago: TimeInterval = 0) -> Bool {
        guard let shown else { return false }
        let source = self.source
        // Step 2 and on grow the last run; anything else starts a new one.
        let continuing = step > 1 ? lastAgentRun.flatMap { $0.notes == notes ? $0.turn : nil } : nil
        let turn = continuing ?? IdempotencyKey("debug-agent-messages-\(UUID().uuidString)")
        if continuing == nil { agentRunStart = Date().addingTimeInterval(-ago) }
        lastAgentRun = (turn, notes)
        let start = agentRunStart
        let count = step > 0 ? min(step, all.count) : all.count
        // task-owner: a few mock events, ends when the mock source has published them
        Task { [weak self] in
            var target = shown
            if let team, continuing == nil, let chat = await self?.showChat(team: team) { target = chat }
            if continuing == nil {
                let me = await source.me.id
                _ = await source.post("What did you tell the agents just now?", from: me, in: target.conversation, key: .make())
                _ = await source.post("I sent five messages and got one report back.", from: target.chief, in: target.conversation, key: turn)
            }
            let messages = all.prefix(count).enumerated().map { index, m in
                HomeAgentRun.Message(id: "step-\(index)", sequence: UInt64(index + 1), revision: 1, peer: m.peer,
                                     outgoing: m.outgoing, text: m.text, date: start.addingTimeInterval(Double(index)),
                                     // The queued run: every agent but the first waits for a slot.
                                     queued: queued && m.outgoing && index > 0)
            }
            // Each step is a newer revision of the run (one more message each).
            var revision: UInt64 = 0
            for _ in messages { revision += 1 }
            let run = HomeAgentRun(conversation: target.conversation, id: turn.rawValue, author: target.chief, turn: turn,
                                   answers: [], revision: revision, messages: messages)
            await source.streamLive(.run(HomeLiveRunChange(conversation: target.conversation, author: target.chief, run: turn.rawValue,
                                                           turn: turn, status: count < all.count ? "running" : "done", agentRun: run)))
            if ago > 0 {
                // Each agent's session began a while after the Chief told it (spawn, then the queue), as the Chief's lanes
                // say: its pill counts from there (user 2026-11-20), not from the tell.
                let starts = Dictionary(all.enumerated().map { ($1.peer, start.addingTimeInterval(Double(120 + 60 * $0))) },
                                        uniquingKeysWith: min)
                self?.store.agentsStarted(Set(starts.keys), startedAt: starts)
            }
            if let expanded { _ = self?.debugAgentFolds(expanded: expanded) }
        }
        return true
    }

    /// Opens or closes the agents row of the last run (its messages and its stopped agents), as a click
    /// on it does. False before a run.
    @discardableResult
    public func debugAgentFolds(expanded: Bool) -> Bool {
        guard let shown, let last = lastAgentRun else { return false }
        let group = HomeAgentMessageRow.groupID(author: shown.chief, anchor: last.turn)
        if store.isAgentMessagesExpanded(group, in: shown.conversation) != expanded {
            store.toggleAgentMessages(group, in: shown.conversation)
        }
        return true
    }

    #if DEBUG
    /// The Agent Messages Playground's state: draws the agent-message headers in `style` (and redraws the chat),
    /// shows the team chat or the Chief's own with the playground's run in it, and opens or closes its folds.
    /// Before the conversation shows, it is what the fixture shows first.
    public func debugPlayground(style: HomeAgentFoldStyle, expanded: Bool, team: Bool) {
        let was = playground
        playground = (style, expanded, team)
        guard shown != nil else { return }
        if was?.style != style { view?.transcript.debugSetAgentFoldStyle(style, onPill: onPill) }
        if was?.team != team || lastAgentRun == nil {
            _ = postAgentRun(Self.agentPlayground, notes: false, team: team, step: 0, expanded: expanded)
        } else if was?.expanded != expanded {
            debugAgentFolds(expanded: expanded)
        }
    }

    /// The playground's run: three agents told, one of them reporting back, and two that stopped with no report.
    private static let agentPlayground: [(peer: String, outgoing: Bool, text: String)] = [
        ("a959", true, """
        Sidebar alignment fix

        Fix the sidebar alignment: the header and the New Workspace row share one left edge. Measure both in \
        the real app at 100% and 200%, light and dark. Root cause first, then a failing test, then the fix. \
        cmux-ci urgent, rebase, plain push to feat-cmux-next. Report OLD..NEW with before and after shots.
        """),
        ("a931", true, """
        Nightly appcast rebuild

        Rebuild the nightly appcast on an owned Mac mini (never Blacksmith), check the feed and the installed \
        NIGHTLY are on the same build, then plain push.
        """),
        ("a940", true, """
        First-click button audit

        Audit every button for first-click response, active and inactive window. Fix the causes and add a CI guard.
        """),
        ("a959", false, "Done: both rows now start at 12 pt. Landed 41f05ff..631d310 on feat-cmux-next."),
        ("a933", false, "(stopped without a report: its session is Disconnected)"),
        ("a936", false, "(stopped without a report: its session is Disconnected)"),
    ]
    #endif

    /// The queued fixture run: one agent at work, then three the Chief queued behind its cap (in its real wording).
    private static let agentQueue: [(peer: String, outgoing: Bool, text: String)] = [
        ("a1031", true, "Title: Zoom indicator top-right\n\nMove the zoom badge to the pane's top-right corner; a click unzooms."),
        ("a1032", true, "Title: Workspace favicon follows focus\n\nEach workspace's icon follows the last tab focused there."),
        ("a1033", true, "Title: Swift new tab page\n\nBuild a native new tab page for browser tabs."),
        ("a1034", true, "Title: Custom sidebar JS backend\n\nA JS backend drives a native sidebar through declarative rows; example preset from the last 24h of PRs."),
    ]

    /// The notes fixture run: five status notes in the Chief producer's words, a real report.
    private static let agentNotes: [(peer: String, outgoing: Bool, text: String)] =
        ["a931", "a933", "a936", "a939", "a940"].map { ($0, false, "(stopped without a report: its session is Disconnected)") }
        + [("a891", false, "Fixed the stuck nightly feed: the feed and the installed NIGHTLY are on the same build. [run 41156389247](https://github.com/manaflow-ai/cmux/actions/runs/41156389247)")]

    /// The fixture run's messages (made-up agents and work, in the Chief's real wording).
    private static let agentMessages: [(peer: String, outgoing: Bool, text: String)] = [
        ("a938", true, "Buttons respond first click: test every button with one click, active and inactive window; fix the causes; add a CI guard."),
        ("a917", true, "Default picked: reserve one Mac mini's nightly slot so PR jobs stay off it, then land slice 2 with a plain push."),
        ("a934", true, "Add auto-archive: off by default, 3 days idle, in the Tidy Up dialog and Settings."),
        ("a929", true, "Hold the push until the fleet runs finish, then plain push to feat-cmux-next."),
        ("a888", true, "Check Text Size in the app and post light and dark shots.\n[Error: outcome: refused: agent was cancelled]"),
        ("a891", false, "Fixed the stuck nightly feed: the feed and the installed NIGHTLY are on the same build. [run 41156389247](https://github.com/manaflow-ai/cmux/actions/runs/41156389247)"),
    ]

    private func addAttachments(in id: ConversationID) async {
        guard let files = try? await HomeFixtureMedia.make(), !Task.isCancelled else { return }
        for file in files {
            guard let prepared = try? await store.prepareAttachment(fileURL: file, keepLocation: false) else { continue }
            try? await store.send(conversation: id, text: "", attachments: [prepared])
        }
    }
}
/// No acpmux connection or app-person proof exists in this mock. The production pointer gate
/// still has to accept the gesture before a successful decision can be recorded by Home.
@MainActor private final class HomeFixtureApprovalDecider: HomeApprovalDeciding {
    let decision: HomeApprovalDecision
    private(set) var attempts: [Bool] = []
    init(_ decision: HomeApprovalDecision) { self.decision = decision }
    static func result(_ value: String) -> HomeApprovalDecision? {
        switch value { case "answered": .answered; case "refused": .refused; case "expired": .expired; default: nil }
    }
    func decide(_ request: HomeApprovalRequest, allow: Bool,
                through gate: @escaping @Sendable (() -> Void) -> Bool) async -> HomeApprovalDecision {
        attempts.append(allow)
        if decision == .answered, !gate({}) { return .refused }
        return decision
    }
}
#endif
