import AppKit
@testable import CmuxHomeCore
import Foundation
import Network
import os
import Testing
@testable import MessagesLabHome

/// Lawrence, 2026-12-06: "when i click open dev build, ideally it opens to the right; but lowkey it would be even
/// nicer if it was like a beautiful liquid glass button; that i can just click and has loading indicator with %
/// updating". Every agent report ends with `## [▶ Open dev build](<the tag opener's link>)`; in Home that line is
/// a glass card (HomeActionCardRowProvider) whose click opens or downloads the build through the cmux hq opener,
/// with the opener's live percent, and never a browser tab.
@MainActor @Suite(.serialized) struct HomeActionCardTests {
    static let tag = "pr-74371-0ff6350e"
    static let opener = "http://127.0.0.1:" + String(HomeActionCards.openerPort)
    static let link = opener + "/" + tag
    static let report = "Fixed at the cause.\n\n## [▶ Open dev build](\(link))\n\nCheck the Gmail rows at Large text."

    init() {
        _ = NSApplication.shared
        HomeMarkdownPolicy.install()
        HomeActionCardRowProvider.install()
    }

    static func cards(_ parts: [Part]) -> [HomeActionCard] {
        parts.compactMap { if case let .custom(c) = $0 { HomeActionCardRowProvider.payload(c) } else { nil } }
    }

    // MARK: Markdown

    @Test func aDevBuildLinkOnItsOwnLineIsACardInItsPlace() throws {
        let parts = HomeMapping.parts(.text(Self.report), markdown: true)
        #expect(parts.count == 3, "words, the card, words: \(parts)")
        let card = try #require(Self.cards(parts).first)
        #expect(card.kind == .devBuild && card.id == Self.tag && card.pullRequest == 74371)
        #expect(card.label == "Open dev build")
        guard parts.count == 3, case .custom = parts[checked: 1] else { Issue.record("the card is not between the words: \(parts)"); return }
    }

    @Test func everyLinkShapeAgentsWriteMakesACard() {
        let localhost = "http://localhost:" + String(HomeActionCards.openerPort) + "/" + Self.tag
        for line in ["[▶ Open dev build](\(Self.link))", "**[Open dev build](\(Self.link))**", "- [dev build](\(Self.link))",
                     "<\(Self.link)>", "## [▶ Open dev build](\(Self.opener)/open/\(Self.tag))",
                     "[▶ Open dev build](\(localhost))"] {
            #expect(Self.cards(HomeMapping.parts(.text(line), markdown: true)).count == 1, "no card for \(line)")
        }
    }

    @Test func otherLinksAndCodeStayText() {
        let otherPort = "http://127.0.0.1:8080/" + Self.tag
        let https = "https://127.0.0.1:" + String(HomeActionCards.openerPort) + "/" + Self.tag
        for text in ["See [the build](\(Self.link)) and try it.", "```\n[▶ Open dev build](\(Self.link))\n```",
                     "[health](\(Self.opener)/healthz)", "[tags](\(Self.opener)/tags)",
                     "[status](\(Self.link)?check=1)", "[x](\(otherPort))", "[x](\(https))", "[x](\(Self.opener)/_cmux-hq/menu)"] {
            #expect(Self.cards(HomeMapping.parts(.text(text), markdown: true)).isEmpty, "a card for \(text)")
        }
        // A person's own text is no agent Markdown: it stays a message.
        #expect(Self.cards(HomeMapping.parts(.text(Self.report), markdown: false)).isEmpty)
    }

    // MARK: Clicks

    final class NoWake: ChatWakeScheduler {
        func schedule(after seconds: Double, _ action: @escaping @MainActor @Sendable () -> Void) {}
        func cancel() {}
    }

    private func controller(_ text: String) -> (NSWindow, ChatController) {
        let me = ParticipantID("user_me"), chief = ParticipantID("agent_chief")
        let people = [CmuxHomeCore.Participant(id: me, kind: .human, displayName: "Me"),
                      CmuxHomeCore.Participant(id: chief, kind: .agent, displayName: "Chief", agentClass: .chief)]
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let items = [TranscriptItem(key: IdempotencyKey("k1"), seq: Seq(1), author: chief, parts: [.text(text)],
                                    createdAt: base, delivery: .committed, messageID: MessageID("msg_1"))]
        let summary = ConversationSummary(id: ConversationID("conv_cards"), title: "Chief", participants: people, lastSeq: 1,
                                          createdAt: base, updatedAt: base, readCursors: [:], readCursorTimes: [:])
        var core = ProjectionCore(me: me)
        let (conv, w) = core.install(ConversationID("conv_cards"), items: items, summary: summary)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 420), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        let controller = ChatController(host: HostView(frame: NSRect(x: 0, y: 0, width: 620, height: 420)), wake: NoWake())
        window.contentView = controller.host
        controller.install(conv, windowStart: w.start, total: w.total)
        controller.host.layoutSubtreeIfNeeded()
        controller.demo?.layoutIfNeeded()
        controller.demo?.collection.layoutIfNeeded()
        return (window, controller)
    }

    private func cardPoint(_ controller: ChatController) -> CGPoint? {
        let b = controller.host.bounds
        for y in stride(from: b.minY, to: b.maxY, by: 3) {
            for x in stride(from: b.minX, to: b.maxX, by: 3) {
                let p = CGPoint(x: x, y: y)
                guard let hit = controller.demo?.hit(p), case .custom(let c) = hit.row.part,
                      let card = HomeActionCardRowProvider.payload(c) else { continue }
                let local = CGPoint(x: p.x - hit.body.minX, y: p.y - hit.body.minY)
                if HomeActionCardRowProvider.layout(card.style, width: hit.body.width).button.contains(local) { return p }
            }
        }
        return nil
    }

    @Test func aClickOnTheCardOpensTheBuildAndNoPage() throws {
        let (window, controller) = controller(Self.report)
        var tapped: [MessagesLabHome.PartRef] = [], pages: [URL] = []
        controller.actionCardAction = { tapped.append($0) }
        controller.onOpenLink = { url, _ in pages.append(url) }
        let p = try #require(cardPoint(controller), "no card drawn in the transcript")
        #expect(controller.clickTaker(p) == "an action card")
        #expect(tapped.count == 1 && pages.isEmpty)
        withExtendedLifetime(window) {}
    }

    @Test func aDevBuildLinkInASentenceOpensTheBuildAndNoPage() throws {
        let (window, controller) = controller("The build: [pr-74371](\(Self.link)) is up.")
        var builds: [String] = [], pages: [URL] = []
        controller.onDevBuildLink = { tag, _ in builds.append(tag) }
        controller.onOpenLink = { url, _ in pages.append(url) }
        let b = controller.host.bounds
        var clicked = false
        outer: for y in stride(from: b.minY, to: b.maxY, by: 2) {
            for x in stride(from: b.minX, to: b.maxX, by: 2) {
                let p = CGPoint(x: x, y: y)
                guard let hit = controller.demo?.hit(p), controller.linkURL(at: p)?.absoluteString == Self.link else { continue }
                #expect(controller.openLink(hit, at: p))
                clicked = true
                break outer
            }
        }
        #expect(clicked, "no point on the link")
        #expect(builds == [Self.tag] && pages.isEmpty, "builds \(builds), pages \(pages)")
        withExtendedLifetime(window) {}
    }

    // MARK: The opener's stream

    /// A tiny HTTP server: GET answers with `events` as Server-Sent Events, then closes; POST answers 202 and
    /// counts the open. `refuse` plays an older opener: every request answers that status.
    final class FakeOpener: @unchecked Sendable {
        let listener: NWListener
        let events: [String]
        let refuse: Int?
        private let lock = NSLock()
        private var openCount = 0
        var opens: Int { lock.withLock { openCount } }
        var port: UInt16 { listener.port?.rawValue ?? 0 }

        init(events: [String], refuse: Int? = nil) throws {
            self.events = events
            self.refuse = refuse
            listener = try NWListener(using: .tcp, on: .any)
            listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        }

        func start() async {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                let resumed = OSAllocatedUnfairLock(initialState: false)
                listener.stateUpdateHandler = { state in
                    guard case .ready = state else { return }
                    if resumed.withLock({ was in defer { was = true }; return !was }) { done.resume() }
                }
                listener.start(queue: .global())
            }
        }

        private func serve(_ connection: NWConnection) {
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [self] data, _, _, _ in
                let head = String(decoding: data ?? Data(), as: UTF8.self)
                let body: String
                if let refuse {
                    if head.hasPrefix("POST ") { lock.withLock { openCount += 1 } }
                    body = "HTTP/1.1 \(refuse) Refused\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                } else if head.hasPrefix("POST ") {
                    lock.withLock { openCount += 1 }
                    let json = #"{"outcome":"restoring","tag":"t1"}"#
                    body = "HTTP/1.1 202 Accepted\r\nContent-Type: application/json\r\nContent-Length: \(json.utf8.count)\r\nConnection: close\r\n\r\n" + json
                } else {
                    body = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
                        + events.map { "event: build\ndata: \($0)\n\n" }.joined()
                }
                connection.send(content: Data(body.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }

    @Test func theCardFollowsTheOpenersEventsAndAClickPostsOpen() async throws {
        let events = [#"{"installed":false,"state":"absent","tag":"t1"}"#,
                      #"{"installed":false,"percent":37,"receivedBytes":37,"state":"downloading","tag":"t1","totalBytes":100}"#,
                      #"{"installed":true,"state":"ready","tag":"t1"}"#]
        let opener = try FakeOpener(events: events)
        await opener.start()
        defer { opener.listener.cancel() }
        let base = try #require(URL(string: "http://127.0.0.1:\(opener.port)"))
        let client = HomeDevBuildClient(base: base)
        var seen: [HomeActionCardState.Phase] = []
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            var resumed = false
            client.onChange = {
                let phase = client.states["t1"]?.phase ?? .unknown
                if seen.last != phase { seen.append(phase) }
                if phase == .ready, !resumed { resumed = true; done.resume() }
            }
            client.watch(["t1"])
        }
        #expect(seen == [.absent, .downloading, .ready], "states \(seen)")
        client.stop()

        // A click posts open; the opener's stream then says what happens.
        let clicked = HomeDevBuildClient(base: base)
        let link = try #require(URL(string: Self.link))
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            var resumed = false
            clicked.onChange = {
                if clicked.states["t1"]?.phase == .ready, !resumed { resumed = true; done.resume() }
            }
            clicked.open("t1", link: link)
        }
        #expect(opener.opens == 1)
        // Review fix: a click on a ready build only brings it to the front, and the opener may send nothing for
        // that: the card keeps Show instead of Opening… for good.
        clicked.open("t1", link: link)
        #expect(clicked.states["t1"]?.phase == .ready)
        clicked.stop()
    }

    /// Review fix: an older opener answers 405 to the POST (and 400 to the stream). The click then hands
    /// the link to the system, as before the card, and the card does not show a failure.
    @Test func anOlderOpenerOpensTheLinkAsBefore() async throws {
        for refused in [405, 404, 400] {
            let opener = try FakeOpener(events: [], refuse: refused)
            await opener.start()
            defer { opener.listener.cancel() }
            let base = try #require(URL(string: "http://127.0.0.1:\(opener.port)"))
            let client = HomeDevBuildClient(base: base)
            let link = try #require(URL(string: Self.link))
            var handed: [URL] = []
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                client.openLink = { handed.append($0); done.resume() }
                client.open("t1", link: link)
            }
            #expect(handed == [link], "HTTP \(refused)")
            #expect(client.states["t1"]?.phase == .unknown, "HTTP \(refused): \(String(describing: client.states["t1"]))")
            // The next click goes straight to the link.
            client.openLink = { handed.append($0) }
            client.open("t1", link: link)
            #expect(handed.count == 2 && opener.opens == 1, "HTTP \(refused)")
            // Review fix: after a pause the opener is asked again (it may have been updated since); a refusal no
            // longer holds until the app quits.
            let later = ContinuousClock.now + HomeDevBuildClient.olderOpenerPause + .seconds(1)
            client.now = { later }
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                client.openLink = { handed.append($0); done.resume() }
                client.open("t1", link: link)
            }
            #expect(handed.count == 3 && opener.opens == 2, "HTTP \(refused)")
            client.stop()
        }
        #expect(HomeDevBuildClient.retryDelay(attempt: 0) == .seconds(1))
        #expect(HomeDevBuildClient.retryDelay(attempt: 9) == .seconds(30))
    }

    /// A dev build link clicked outside Home (an agent chat, a terminal): the opener opens the build and the
    /// link does not open; an older opener (405) or no opener opens the link as before; an opener's error (500)
    /// opens nothing (its page would start the same failed restore again).
    @Test func aLinkOutsideHomeAsksTheOpenerElseOpensTheLink() async throws {
        #expect(HomeDevBuildLink.tag(try #require(URL(string: Self.link))) == Self.tag)
        #expect(HomeDevBuildLink.tag(try #require(URL(string: Self.opener + "/tags"))) == nil)
        // The app's link path: a dev build link asks the opener, never a browser tab. Shift-Command (the other
        // browser), a terminal's Option-click (the cmux browser) and other links are not taken.
        var asked: [String] = []
        func clicked(_ raw: String, other: Bool = false, explicit: Bool = false) throws -> Bool {
            HomeDevBuildLink.openClicked(try #require(URL(string: raw)), otherTarget: other, explicit: explicit) { asked.append($0) }
        }
        #expect(try clicked(Self.link))
        #expect(try clicked(Self.opener + "/open/" + Self.tag))
        #expect(try !clicked(Self.link, other: true))
        #expect(try !clicked(Self.link, explicit: true))
        for raw in [Self.opener + "/healthz", Self.link + "?check=1", "http://127.0.0.1:3000/" + Self.tag,
                    "https://github.com/manaflow-ai/cmux/pull/75670"] {
            #expect(try !clicked(raw), "\(raw)")
        }
        #expect(asked == [Self.tag, Self.tag])

        func click(_ base: URL) async -> (outcome: HomeDevBuildLink.Outcome, fellBack: Int) {
            var fellBack = 0
            let outcome = await withCheckedContinuation { (done: CheckedContinuation<HomeDevBuildLink.Outcome, Never>) in
                HomeDevBuildLink(base: base).open("t1", fallback: { fellBack += 1 }, done: { done.resume(returning: $0) })
            }
            return (outcome, fellBack)
        }
        let opener = try FakeOpener(events: [])
        await opener.start()
        let answered = await click(try #require(URL(string: "http://127.0.0.1:\(opener.port)")))
        #expect(answered.outcome == .opened && answered.fellBack == 0 && opener.opens == 1, "\(answered)")
        opener.listener.cancel()

        for (status, expected) in [(405, HomeDevBuildLink.Outcome.fellBack), (500, .failed)] {
            let refusing = try FakeOpener(events: [], refuse: status)
            await refusing.start()
            let result = await click(try #require(URL(string: "http://127.0.0.1:\(refusing.port)")))
            #expect(result.outcome == expected && result.fellBack == (expected == .fellBack ? 1 : 0) && refusing.opens == 1, "HTTP \(status): \(result)")
            refusing.listener.cancel()
        }

        // No opener: port 9 (discard) on loopback has no listener.
        let none = await click(try #require(URL(string: "http://127.0.0.1:9")))
        #expect(none.outcome == .fellBack && none.fellBack == 1, "\(none)")
        #expect(HomeDevBuildLink.outcome(status: 0, error: URLError(.timedOut)) == .failed)
    }

    /// The agent chat's card (webviews `conversation/DevBuildCard.tsx`) says what Home's card says: the same status
    /// line, the same button word, the progress, and the dot.
    @Test func theChatCardSaysWhatTheHomeCardSays() {
        #expect(HomeDevBuildFeed.face(tag: Self.tag, state: nil) == nil)
        var downloading = HomeActionCardState(phase: .downloading)
        downloading.percent = 37
        downloading.receivedBytes = 37_000_000
        downloading.totalBytes = 100_000_000
        let busy = HomeDevBuildFeed.face(tag: Self.tag, state: downloading)
        #expect(busy?.button == "37%")
        #expect(busy?.progress == 0.37)
        #expect(busy?.busy == true)
        #expect(busy?.status.hasPrefix(CmuxStrings.actionCardDownloading) == true)
        #expect(busy?.dot == nil)
        let absent = HomeDevBuildFeed.face(tag: Self.tag, state: HomeActionCardState(phase: .absent))
        #expect(absent == HomeDevBuildFeed.Face(status: Self.tag + " \u{00B7} " + CmuxStrings.actionCardAbsent,
                                               button: CmuxStrings.actionCardOpen, progress: nil, busy: false, dot: nil))
        let ready = HomeDevBuildFeed.face(tag: Self.tag, state: HomeActionCardState(phase: .ready))
        #expect(ready?.button == CmuxStrings.actionCardShow && ready?.dot == .ready && ready?.busy == false)
        let failed = HomeDevBuildFeed.face(tag: Self.tag, state: HomeActionCardState(phase: .failed, detail: "Not in the build cache"))
        #expect(failed == HomeDevBuildFeed.Face(status: "Not in the build cache", button: CmuxStrings.actionCardOpen,
                                               progress: nil, busy: false, dot: .failed))
    }

    @Test func anEventSaysWhatTheCardShows() throws {
        let state = try #require(HomeDevBuildClient.state(fromEvent:
            #"{"percent":42,"receivedBytes":420,"state":"downloading","tag":"t","totalBytes":1000}"#))
        #expect(state.phase == .downloading && state.percent == 42 && state.totalBytes == 1000)
        #expect(HomeActionCardRowProvider.buttonTitle(state) == "42%")
        #expect(HomeActionCardRowProvider.progress(state) == 0.42)
        #expect(HomeDevBuildClient.state(fromEvent: #"{"state":"fleet_building","tag":"t"}"#)?.phase == .fleet)
        #expect(HomeDevBuildClient.state(fromEvent: #"{"state":"fleet_failed","detail":"no build","tag":"t"}"#)?.detail == "no build")
        #expect(HomeDevBuildClient.state(fromEvent: "not json") == nil)
    }

    // MARK: Cost

    /// The task's bar: p95 render cost per card under 1 ms. Draws every state in both looks, light and dark,
    /// into a 2x row bitmap the way the row bitmap threads do.
    @Test func drawingACardCost() throws {
        let ctx = try #require(CGContext(data: nil, width: 800, height: 160, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue))
        ctx.scaleBy(x: 2, y: -2)
        ctx.translateBy(x: 0, y: -80)
        let states: [HomeActionCardState] = [.init(phase: .absent), .init(phase: .downloading, percent: 37, receivedBytes: 37, totalBytes: 100),
                                             .init(phase: .preparing, percent: 100), .init(phase: .ready),
                                             .init(phase: .failed, detail: "Not in the build cache")]
        var card = try #require(HomeActionCards.card(label: "▶ Open dev build", url: Self.link))
        let renderer = HomeActionCardRowProvider()
        // Warm the symbol and gradient caches, as the first row drawn does.
        for style in HomeActionCardStyle.allCases {
            card.style = style
            renderer.draw(card, in: ctx, origin: .zero, width: 380, dark: true)
            renderer.draw(card, in: ctx, origin: .zero, width: 380, dark: false)
        }
        var samples: [Double] = []
        for i in 0..<1_000 {
            card.state = states[checked: i % states.count] ?? .init()
            if card.state.phase == .downloading {
                // A live download: a new percent each time (no state repeats, as each whole percent redraws).
                card.state.percent = i % 101
                card.state.receivedBytes = Int64(i % 101) * 3_660_000
                card.state.totalBytes = 366_000_000
            }
            card.style = i % 2 == 0 ? .card : .button
            let t0 = DispatchTime.now().uptimeNanoseconds
            renderer.draw(card, in: ctx, origin: .zero, width: 380, dark: i % 4 < 2)
            samples.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000)
        }
        samples.sort()
        let p50 = samples[checked: samples.count / 2] ?? 0, p95 = samples[checked: samples.count * 95 / 100] ?? 0
        // The number goes to the log (and the PR); perf never fails a test run (AGENTS.md).
        print("action card draw: p50 \(String(format: "%.3f", p50)) ms, p95 \(String(format: "%.3f", p95)) ms, max \(String(format: "%.3f", samples.last ?? 0)) ms (1000 draws)")
        #expect(p50 > 0)
    }
}
