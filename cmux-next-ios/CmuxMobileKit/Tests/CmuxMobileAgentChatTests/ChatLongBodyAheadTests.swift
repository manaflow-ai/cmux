#if os(iOS)
@testable import CmuxMobileAgentChat
import CmuxMobileMarkdown
import Foundation
import Testing
import UIKit

/// While an older page goes in, its SwiftUI rows are measured off screen a few milliseconds a frame
/// (`ChatSteadyHeights`). Another agent's long message (`ChatNativeMarkdownBody`) was laid out inside that
/// measure, on the main thread: 13 to 17 ms of one frame for a 16 KB message, the stream pass's worst
/// frames in the chat bench. Its layout is now made off the main thread first, and the row is measured
/// once it is there.
@MainActor
@Suite(.serialized) struct ChatLongBodyAheadTests {
    /// A long agent report: headings, paragraphs and a list, as the stress profile's agent messages.
    static func report(bytes: Int) -> String {
        var out = "## Delay window\n\n"
        var line = 0
        while out.utf8.count < bytes {
            switch line % 4 {
            case 0: out += "The relay answered in \(150 + line % 30) ms at p50 and the dialer kept its **backoff** capped at thirty seconds; `jitter(\(line))` stayed in bounds.\n\n"
            case 1: out += "- run \(line): window \(line % 7) of 7, \(line % 97) ms, ok\n- retry \(line): none\n\n"
            case 2: out += "### Step \(line)\n\n"
            default: out += "Nothing else moved: the Mac kept its grid and the phone re-wrapped the lines itself, as before.\n\n"
            }
            line += 1
        }
        return out
    }

    static func row(_ text: String, notice: Bool = false, id: String = "u-long") -> ChatRow {
        var incoming = AgentIncoming(messages: [.init(sender: "a12", text: text)], raw: text)
        if notice { incoming.notice = true }
        return ChatRow(id: id, turnID: "t", kind: .incoming(incoming, attachments: [], at: Date(timeIntervalSince1970: 0)), gap: 0)
    }

    static func waitUntil(_ done: () -> Bool) async throws {
        // Ends as soon as it is done; the minute only stops a hang.
        let end = ContinuousClock.now + .seconds(60)
        while !done(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func onlyAnotherAgentsLongMessageWaitsForItsLayout() {
        let long = Self.report(bytes: 16_000)
        #expect(ChatNativeMarkdownBody.longBody(of: Self.row(long)) == long)
        // Short messages and notices (they fold, `ChatLongBody`) measure as before.
        #expect(ChatNativeMarkdownBody.longBody(of: Self.row("Done: landed the fix.")) == nil)
        #expect(ChatNativeMarkdownBody.longBody(of: Self.row(long, notice: true)) == nil)
        #expect(ChatNativeMarkdownBody.isReady(Self.row("Done."), cellWidth: 390, category: .large))
        // A steered card is the same card.
        let steer = SteeredMessage(promptID: "p", text: long, at: Date(timeIntervalSince1970: 0),
                                   incoming: AgentIncoming(messages: [.init(sender: "a1", text: long)], raw: long))
        #expect(ChatNativeMarkdownBody.longBody(of: ChatRow(id: "s", turnID: "t", kind: .steer(steer), gap: 0)) == long)
    }

    /// The layout made ahead is the one the off-screen measure asks for: the card's body width
    /// (`cardBodyInset`) and the transcript's text size, so the measure lays nothing out itself.
    @Test func aLongAgentMessageIsLaidOutOffTheMainThreadBeforeItsMeasure() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        // The text size the transcript's traits carry (a hostless test's window has none of its own).
        window.traitOverrides.preferredContentSizeCategory = .large
        let list = UIView(frame: window.bounds)
        window.addSubview(list)
        window.isHidden = false
        defer { window.isHidden = true }
        let steady = ChatSteadyHeights()
        steady.attach(to: list)
        let row = Self.row(Self.report(bytes: 16_000))
        let width: CGFloat = 390

        #expect(!steady.bodyIsReady(row, width: width))
        try await Self.waitUntil { steady.bodyIsReady(row, width: width) }
        #expect(steady.bodyIsReady(row, width: width))

        let context = ChatRowContext(store: AgentChatStore(source: SilentSource()), surface: AgentChatSurface())
        let text = try #require(ChatNativeMarkdownBody.longBody(of: row))
        let height = steady.measure(row, context: context, width: width)
        #expect(ChatNativeMarkdownBody.madeOnMain[text] == nil)
        #expect(height > 1_500)
    }

    /// A row waiting in the measure queue is measured once its body is laid out, and lands with its height.
    @Test func aQueuedRowWaitsForItsBodyThenLands() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        // The text size the transcript's traits carry (a hostless test's window has none of its own).
        window.traitOverrides.preferredContentSizeCategory = .large
        let list = UIView(frame: window.bounds)
        window.addSubview(list)
        window.isHidden = false
        defer { window.isHidden = true }
        let steady = ChatSteadyHeights()
        steady.attach(to: list)
        // The layout is made at utility priority: on a busy Mac it took longer than the half second a row waits,
        // and the row was then measured on the main thread, as designed. Here the wait is what is tested.
        steady.bodyWaitFrames = .max
        let rows = [Self.row(Self.report(bytes: 18_000), id: "u-a"), Self.row("Short note.", id: "u-b")]
        let context = ChatRowContext(store: AgentChatStore(source: SilentSource()), surface: AgentChatSurface())
        steady.width = { 390 }
        steady.context = { context }
        steady.pending = { id in
            guard let row = rows.first(where: { $0.id == id }), steady.height(id, .init(revision: 1, fold: 0, hosted: true)) == nil else { return nil }
            return (row, .init(revision: 1, fold: 0, hosted: true))
        }
        var landed: [String] = []
        steady.landed = { landed += $0 }
        steady.setQueue(rows.map(\.id))
        try await Self.waitUntil { landed.count == 2 }
        #expect(Set(landed) == ["u-a", "u-b"])
        #expect(ChatNativeMarkdownBody.madeOnMain[ChatNativeMarkdownBody.longBody(of: rows[0]) ?? ""] == nil)
        #expect((steady.height("u-a", .init(revision: 1, fold: 0, hosted: true)) ?? 0) > 1_500)
    }

    /// A long message's labels: the ones near the screen get their text before the frame commits, the far
    /// ones a frame at a time, so a 16 KB message coming into view never draws all of its text in one frame.
    @Test func aLongMessageDrawsNearTheScreenFirstThenAFrameAtATime() async throws {
        let text = Self.report(bytes: 16_500)
        let width: CGFloat = 322
        let height = ChatNativeMarkdownBody.layout(text, width: width, category: .large).height
        #expect(height > 3_000)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let view = ChatNativeMarkdownBodyView()
        // Its top a third down the screen: most of it is below.
        view.frame = CGRect(x: 34, y: 300, width: width, height: height)
        window.addSubview(view)
        window.isHidden = false
        defer { window.isHidden = true }
        view.show(text, category: .large)
        view.layoutIfNeeded()
        let body = try #require(view.subviews.compactMap { $0 as? NativeMarkdownView }.first)
        body.layoutIfNeeded()
        let labels = body.subviews.compactMap { $0 as? UILabel }.filter { !$0.isHidden }
        // Cut into labels of about `pieceLength` characters at paragraph ends, each where its lines are.
        #expect(labels.count > 8)
        for (upper, lower) in zip(labels, labels.dropFirst()) { #expect(lower.frame.minY >= upper.frame.maxY - 0.5) }
        // Every label on screen has its text; far below it, they wait.
        for label in labels where label.convert(label.bounds, to: window).intersects(window.bounds) {
            #expect((label.attributedText?.length ?? 0) > 0)
        }
        #expect(body.unfilledLabels > 0)
        let far = try #require(labels.last)
        #expect(far.attributedText == nil)
        // Read aloud all the same.
        #expect(far.accessibilityLabel?.isEmpty == false)
        try await Self.waitUntil { body.unfilledLabels == 0 }
        #expect(body.unfilledLabels == 0)
        #expect(labels.allSatisfy { ($0.attributedText?.length ?? 0) > 0 })
    }

    /// Laid-out bodies are let go oldest first: one more than the cache holds drops only the oldest, never the
    /// ones just laid out ahead (all of them went at once before, so rows on screen were laid out again).
    @Test func bodyLayoutsAreLetGoOldestFirst() {
        let count = ChatNativeMarkdownBody.keptLimit + 1
        let texts = (0..<count).map { "Report \($0): the relay answered in \($0) ms and nothing else moved." }
        for text in texts { _ = ChatNativeMarkdownBody.layout(text, width: 301, category: .large) }
        #expect(!ChatNativeMarkdownBody.isLaidOut(texts[0], width: 301, category: .large))
        #expect(texts.dropFirst().allSatisfy { ChatNativeMarkdownBody.isLaidOut($0, width: 301, category: .large) })
    }

    /// The Feed's markdown (`fillsNearWindow` off) sets every label's text at once, as before.
    @Test func theFeedsMarkdownSetsEveryLabelAtOnce() {
        let layout = NativeMarkdownLayout.make(markdown: Self.report(bytes: 8_000), width: 322, styles: NativeTextStyles(category: .large), lineSpacing: 5)
        let view = NativeMarkdownView()
        view.frame = CGRect(x: 0, y: 0, width: 322, height: layout.height)
        view.apply(layout)
        #expect(view.unfilledLabels == 0)
        #expect(view.selectableLabels.allSatisfy { ($0.attributedText?.length ?? 0) > 0 })
    }
}

/// A source that sends nothing.
private final class SilentSource: AgentSessionSource {
    let summary = AgentSessionSummary(id: "s-long", name: "Long", harness: "claude", agentName: "Claude",
                                      cwd: "/Users/me/cmux", workspaceTitle: "cmux", macName: "Mac")
    func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { _ in } }
    func send(_ intent: AgentClientIntent) {}
}
#endif
