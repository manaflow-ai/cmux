#if os(iOS)
import CmuxMobileAgentChat
@testable import CmuxMobileFeed
import Foundation
import SwiftUI
import Testing
import UIKit

/// A change to a row's own state (Show more, a quote, a code card, a question card, Reply, a new line, a
/// sent or refused reply, Copy, a web body measured) never moves the text the reader sees, wherever the
/// row sits. Each case puts the row with its top above the visible top (under the bar), makes the change,
/// and checks the text that must stay: the row's top when the change starts on screen (what is above the
/// change stays where it is read, what is below it moves), the row after it when the change starts above
/// the screen (nothing on screen moves). The list keeps the row after a resized row by default, so a
/// change with no anchor of its own (a late refusal, a web body measured) moved the row's visible text by
/// the change's height.
@MainActor @Suite(.serialized) struct FeedReaderPlaceTests {
    /// What stays put on screen.
    enum Holds: CustomStringConvertible {
        case rowTop, nextRowTop
        var description: String { self == .rowTop ? "the row's top" : "the row after it" }
    }

    @MainActor final class Host {
        let list = FeedListController(context: FeedRowContext(store: FeedStore(items: [])), swipe: FeedSwipeCoordinator(),
                                      control: FeedListControl())
        let window = UIWindow(frame: UIScreen.main.bounds)
        let ids: [String]
        var table: UITableView { list.collectionView! }

        init(_ items: [FeedItem]) {
            ids = items.map(\.id)
            window.rootViewController = FeedCollectionController(collection: list.makeView())
            window.makeKeyAndVisible()
            list.update(items: items, header: AnyView(EmptyView()), signature: AnyHashable(0), headerContent: AnyHashable(0))
        }

        func close() {
            window.endEditing(true)
            window.isHidden = true
        }

        func indexPath(_ id: String) -> IndexPath { IndexPath(row: ids.firstIndex(of: id)!, section: 1) }
        /// The row's top on screen, relative to the visible top (negative: above it, under the bar).
        func top(_ id: String) -> CGFloat { table.rectForRow(at: indexPath(id)).minY - table.contentOffset.y - table.adjustedContentInset.top }
        func height(_ id: String) -> CGFloat { table.rectForRow(at: indexPath(id)).height }
        /// The row's top as the reader sees it now, mid-animation too: the row's and the list's presentation
        /// layers (the model values when nothing animates). Nil when the row has no cell on screen.
        func shownTop(_ id: String) -> CGFloat? {
            guard let cell = table.cellForRow(at: indexPath(id)) else { return nil }
            let row = cell.layer.presentation()?.frame ?? cell.frame
            let origin = table.layer.presentation()?.bounds.minY ?? table.bounds.minY
            return row.minY - origin - table.adjustedContentInset.top
        }
        func next(_ id: String) -> String { ids[ids.firstIndex(of: id)! + 1] }
        func layout(_ id: String) -> FeedRowLayout? { (table.cellForRow(at: indexPath(id)) as? FeedRowCell)?.layout }
        /// The list's DEBUG trace (what moved it), oldest first.
        var trace: [String] { (table.accessibilityValue ?? "").split(separator: "\n").map(String.init) }

        /// Layout passes until nothing is pending and the table's animations (Show more's) have ended;
        /// `sample` runs after each.
        func settle(_ minimum: Duration = .milliseconds(600), sample: () -> Void = {}) async {
            let start = ContinuousClock.now
            var quiet = 0
            while quiet < 4 || ContinuousClock.now - start < minimum {
                window.layoutIfNeeded()
                sample()
                try? await Task.sleep(for: .milliseconds(16))
                quiet = list.hasPendingWork ? 0 : quiet + 1
                if ContinuousClock.now - start > .seconds(20) { break }
            }
        }

        /// Puts row `id`'s top `above` points above the visible top.
        func place(_ id: String, above: CGFloat) async {
            list.scrollTo(id: id, animated: false)
            await settle(.milliseconds(100))
            let row = table.rectForRow(at: indexPath(id))
            table.contentOffset.y = row.minY - table.adjustedContentInset.top + above
            await settle(.milliseconds(100))
        }
    }

    // MARK: Events

    static let now = Date(timeIntervalSince1970: 2_000_000)

    /// The stress Feed's events (long bodies, a diff, a table, math, quotes), each from its own chat so
    /// none folds into a stack, with no live terminal (Reply sends to a chat).
    static func items() -> [FeedItem] {
        (0..<20).map { index in
            var item = FeedStore.stressItem(index: index, now: now.addingTimeInterval(-Double(index) * 37))
            item.tabID = "tab-\(index)"
            item.opensTerminal = false
            return item
        }
    }

    /// Show more's row: the pricing table's diff and table (capped).
    static let long = "stress-12"
    /// A web body (math).
    static let math = "stress-4"
    /// A row that takes Reply, with a quote above its body.
    static let reply = "stress-7"
    /// A pending question.
    static let question = "stress-6"
    /// A permission ask whose command is capped ("Show all N lines").
    static let command = "stress-10"
    /// A row whose quote is long enough to be capped at three lines.
    static let quote = "stress-1"

    static func host() -> Host {
        var items = items()
        if let index = items.firstIndex(where: { $0.id == quote }) {
            items[index].quote = .init(String(repeating: "Make the pricing page work on small phones and check dark mode too. ", count: 5))
        }
        if let index = items.firstIndex(where: { $0.id == command }), case .permission(var request) = items[index].kind {
            let lines = (1...12).map { "  && ./scripts/step-\($0).sh --tag feed --flag value-\($0) \\\\" }.joined(separator: "\n")
            request.toolCall.rawInput = .object(["command": .string("cd ~/Development/cmux \\\\\n" + lines + "\n  && true")])
            items[index].kind = .permission(request)
        }
        return Host(items)
    }

    // MARK: Checking

    /// Runs `change` on row `id`, then checks that what must stay (`holds`) never moved on screen: right after
    /// the change, on every layout pass after it (16 ms apart, where it is laid out and where the reader sees it
    /// mid-animation) and once settled. Keeping the row's top, the list must not have moved for another row
    /// either (no `restore` in its trace): such a move, which the table's update end put back a turn later,
    /// moved the row's text for a moment. `resizes`: the row's height must change.
    static func check(_ host: Host, _ id: String, _ what: String, holds: Holds, resizes: Bool = true,
                      sourceLocation: SourceLocation = #_sourceLocation, _ change: () async -> Void) async {
        let keptID = holds == .rowTop ? id : host.next(id)
        let before = host.top(keptID), heightBefore = host.height(id), offsetBefore = host.table.contentOffset.y
        let traced = Set(host.trace)
        var worst: CGFloat = 0
        func sample() {
            for top in [host.top(keptID), host.shownTop(keptID)].compactMap({ $0 }) where abs(top - before) > abs(worst) { worst = top - before }
        }
        await change()
        sample()
        await host.settle(sample: sample)
        let after = host.top(keptID), heightAfter = host.height(id)
        let moves = host.trace.filter { !traced.contains($0) }
        let state = "row \(id) top \(host.top(id)), height \(heightBefore) -> \(heightAfter), offset \(offsetBefore) -> \(host.table.contentOffset.y), trace \(moves)"
        if resizes {
            #expect(abs(heightAfter - heightBefore) > 1, "\(what): the row's height did not change (\(heightBefore))", sourceLocation: sourceLocation)
        }
        #expect(abs(after - before) <= 0.5, "\(what): \(holds) moved \(after - before) pt on screen (\(state))", sourceLocation: sourceLocation)
        #expect(abs(worst) <= 0.5, "\(what): \(holds) moved \(worst) pt on screen on the way (\(state))", sourceLocation: sourceLocation)
        if holds == .rowTop {
            #expect(!moves.contains { $0.contains(" restore ") }, "\(what): the list moved for another row (\(state))",
                    sourceLocation: sourceLocation)
        }
    }

    // MARK: Show more, a quote, a code card, a question

    @Test func showMoreKeepsTheRowsTopUnderTheBar() async {
        let host = Self.host()
        defer { host.close() }
        await host.settle()
        await host.place(Self.long, above: 30)
        await Self.check(host, Self.long, "Show more, the row's top under the bar", holds: .rowTop) { host.list.rowToggleExpanded(Self.long) }
    }

    /// The body's start is above the screen and its end (where Show more adds lines) on it: what is read
    /// above Show more stays.
    @Test func showMoreKeepsTheBodyBeingReadWhenItsStartIsAboveTheScreen() async {
        let host = Self.host()
        defer { host.close() }
        await host.settle()
        await host.place(Self.long, above: 0)
        guard let body = host.layout(Self.long)?.body.frame else { Issue.record("no layout for the row"); return }
        #expect(body.maxY > body.minY + 120, "the body (\(body)) is too short to leave its end on screen")
        await host.place(Self.long, above: body.minY + 40)
        await Self.check(host, Self.long, "Show more, the body's start above the screen", holds: .rowTop) { host.list.rowToggleExpanded(Self.long) }
    }

    /// Show less whose new end is on screen: the text above it stays; what was below it goes.
    @Test func showLessKeepsTheTextAboveItsNewEnd() async {
        let host = Self.host()
        defer { host.close() }
        await host.settle()
        host.list.rowToggleExpanded(Self.long)
        await host.settle()
        await host.place(Self.long, above: 60)
        await Self.check(host, Self.long, "Show less, its new end on screen", holds: .rowTop) { host.list.rowToggleExpanded(Self.long) }
    }

    /// Show less whose new end is above the screen (a long body read to its end): the row after it stays,
    /// so Show more comes back where Show less was tapped.
    @Test func showLessWithItsNewEndAboveTheScreenKeepsTheRowAfterIt() async {
        let host = Self.host()
        defer { host.close() }
        await host.settle()
        await host.place(Self.long, above: 0)
        let cap = host.layout(Self.long)?.body.frame.maxY ?? 0
        host.list.rowToggleExpanded(Self.long)
        await host.settle()
        let above = cap + 40
        #expect(host.height(Self.long) > above + 60, "the open row (\(host.height(Self.long)) pt) is too short to leave its end on screen")
        await host.place(Self.long, above: above)
        await Self.check(host, Self.long, "Show less, its new end above the screen", holds: .nextRowTop) { host.list.rowToggleExpanded(Self.long) }
    }

    @Test func aQuoteShowingAllItsLinesKeepsTheRowsTop() async {
        let host = Self.host()
        defer { host.close() }
        await host.settle()
        await host.place(Self.quote, above: 8)
        await Self.check(host, Self.quote, "the quote shows all its lines", holds: .rowTop) { host.list.rowToggleQuote(Self.quote) }
    }

    @Test func aCodeCardShowingAllItsLinesKeepsTheRowsTop() async {
        let host = Self.host()
        defer { host.close() }
        await host.settle()
        await host.place(Self.command, above: 30)
        await Self.check(host, Self.command, "the code card shows all its lines", holds: .rowTop) { host.list.rowCodeExpand(Self.command) }
    }

    @Test func aQuestionCardChangeKeepsTheRowsTop() async {
        let host = Self.host()
        defer { host.close() }
        await host.settle()
        await host.place(Self.question, above: 30)
        await Self.check(host, Self.question, "a question card's choice", holds: .rowTop, resizes: false) {
            host.list.rowQuestion(Self.question, .click(row: 1))
        }
    }

    // MARK: Reply

    /// Reply opens, gains lines, and is cancelled, on the first row on screen.
    @Test func replyOpeningGrowingAndClosingKeepsTheRowsTop() async {
        let host = Self.host()
        defer { host.close() }
        await host.settle()
        await host.place(Self.reply, above: 30)
        await Self.check(host, Self.reply, "Reply opens", holds: .rowTop) { host.list.rowToggleReply(Self.reply) }
        await Self.check(host, Self.reply, "the reply gains two lines", holds: .rowTop) { host.list.rowReplyDraft(Self.reply, "one\ntwo\nthree") }
        await Self.check(host, Self.reply, "Reply again (cancelled)", holds: .rowTop) { host.list.rowToggleReply(Self.reply) }
    }

    /// A reply refused at once (no chat to send to): the field closes and the reason shows.
    @Test func aReplyRefusedAtOnceKeepsTheRowsTop() async {
        let host = Self.host()
        let route = FeedRouting.shared.sendPrompt
        defer { host.close(); FeedRouting.shared.sendPrompt = route }
        FeedRouting.shared.sendPrompt = { _, _ in .failed("Open this chat in cmux on the Mac to answer it.") }
        await host.settle()
        await host.place(Self.reply, above: 30)
        host.list.rowToggleReply(Self.reply)
        host.list.rowReplyDraft(Self.reply, "ok")
        await host.settle()
        await Self.check(host, Self.reply, "the reply is refused at once", holds: .rowTop) { host.list.rowSendReply(Self.reply) }
    }

    /// A reply sent, then refused by its chat a moment later (as a Mac's refusal arrives), then the refusal
    /// clears: the line under the reply comes and goes and the row's text stays where it is read.
    @Test func aLateRefusalKeepsTheRowsTop() async {
        let host = Self.host()
        let route = FeedRouting.shared.sendPrompt
        defer { host.close(); FeedRouting.shared.sendPrompt = route }
        let summary = AgentSessionSummary(id: "s", name: "S", harness: "codex", agentName: "Codex", cwd: "~", workspaceTitle: "w", macName: "m")
        let chat = AgentChatStore(source: StartingAgentSource(summary: summary))
        FeedRouting.shared.sendPrompt = { _, _ in .sent(chat) }
        await host.settle()
        await host.place(Self.reply, above: 30)
        host.list.rowToggleReply(Self.reply)
        host.list.rowReplyDraft(Self.reply, "ok")
        await host.settle()
        host.list.rowSendReply(Self.reply)
        await host.settle()
        await Self.check(host, Self.reply, "the chat refuses the reply later", holds: .rowTop) { chat.clientError = "The Mac did not take this reply." }
        await Self.check(host, Self.reply, "the refusal clears", holds: .rowTop) { chat.clientError = nil }
    }

    // MARK: Web bodies, Copy

    @Test func aWebBodyMeasuredKeepsTheRowsTop() async {
        let host = Self.host()
        defer { host.close() }
        await host.settle()
        await host.place(Self.math, above: 20)
        let shown = host.layout(Self.math)?.body.frame.height ?? 0
        await Self.check(host, Self.math, "the web body is measured taller", holds: .rowTop) { host.list.rowWebHeight(Self.math, shown + 120) }
        await Self.check(host, Self.math, "the web body is measured shorter", holds: .rowTop) { host.list.rowWebHeight(Self.math, shown + 30) }
    }

    /// A web body whose end is above the screen (the reader is below it, at the row's footer): nothing on
    /// screen moves when it is measured.
    @Test func aWebBodyAboveTheScreenMovesNothingOnScreen() async {
        let host = Self.host()
        defer { host.close() }
        await host.settle()
        await host.place(Self.math, above: 0)
        let body = host.layout(Self.math)?.body.frame ?? .zero
        let above = body.maxY + 20
        #expect(host.height(Self.math) > above + 20, "the row (\(host.height(Self.math)) pt) is too short to leave its footer on screen")
        await host.place(Self.math, above: above)
        await Self.check(host, Self.math, "the web body above the screen is measured", holds: .nextRowTop) {
            host.list.rowWebHeight(Self.math, body.height + 120)
        }
    }

    @Test func copyMovesNothing() async {
        let host = Self.host()
        defer { host.close() }
        await host.settle()
        await host.place(Self.long, above: 30)
        await Self.check(host, Self.long, "Copy", holds: .rowTop, resizes: false) { host.list.rowCopy(Self.long) }
    }

    // MARK: The keyboard's inset off the window

    /// The keyboard goes down while the Feed is off the window (a chat pushed over it, another tab): back on
    /// the window, the list's bottom inset is the New Task room again, not the keyboard's.
    @Test func theKeyboardsInsetIsGoneWhenItWentDownOffTheWindow() async {
        let host = Self.host()
        defer { host.close() }
        await host.settle()
        host.list.setBottomRoom(68)
        let screen = UIScreen.main.bounds
        func keyboard(_ frame: CGRect) {
            NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil, userInfo: [
                UIResponder.keyboardFrameEndUserInfoKey: NSValue(cgRect: frame),
                UIResponder.keyboardAnimationDurationUserInfoKey: 0.0,
                UIResponder.keyboardAnimationCurveUserInfoKey: 7,
            ])
        }
        keyboard(CGRect(x: 0, y: screen.maxY - 336, width: screen.width, height: 336))
        await host.settle(.milliseconds(100))
        let up = host.table.contentInset.bottom
        #expect(up > 200, "the keyboard's inset (\(up)) did not replace the room")

        let root = host.window.rootViewController
        host.window.rootViewController = nil
        await host.settle(.milliseconds(100))
        keyboard(CGRect(x: 0, y: screen.maxY, width: screen.width, height: 336))
        await host.settle(.milliseconds(100))
        host.window.rootViewController = root
        await host.settle(.milliseconds(200))
        #expect(abs(host.table.contentInset.bottom - 68) <= 0.5,
                "back on the window the inset is \(host.table.contentInset.bottom), not the room (68); with the keyboard up it was \(up)")
    }
}
#endif
