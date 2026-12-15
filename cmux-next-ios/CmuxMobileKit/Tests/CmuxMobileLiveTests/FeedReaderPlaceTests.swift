#if os(iOS)
import CmuxMobileAgentChat
import QuartzCore
@testable import CmuxMobileFeed
@testable import CmuxMobileMarkdown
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
        /// This host's keyboard: its list hears only the frames this test posts. On the default center it
        /// heard every keyboard in the test process (the kit runs every suite at once: another suite's
        /// field taking or leaving the keyboard, a terminal test's hidden frame), and a reply case settled
        /// with the list's keyboard top at the screen's bottom (`keyboard 912`), its field 265 pt under
        /// the keyboard the test raised.
        let keyboardCenter: NotificationCenter
        let list: FeedListController
        let window = UIWindow(frame: UIScreen.main.bounds)
        let ids: [String]
        /// The events as the store last gave them.
        private(set) var items: [FeedItem]
        var table: UITableView { list.collectionView! }

        init(_ items: [FeedItem]) {
            let keyboard = NotificationCenter()
            keyboardCenter = keyboard
            list = FeedListController(context: FeedRowContext(store: FeedStore(items: [])), swipe: FeedSwipeCoordinator(),
                                      control: FeedListControl(), keyboardNotifications: keyboard)
            ids = items.map(\.id)
            self.items = items
            window.rootViewController = FeedCollectionController(collection: list.makeView())
            window.makeKeyAndVisible()
            list.update(items: items, header: AnyView(EmptyView()), signature: AnyHashable(0), headerContent: AnyHashable(0))
        }

        func close() {
            window.endEditing(true)
            window.isHidden = true
        }

        /// The store changes event `id` (a permission resolved on the Mac, a terminal reply's line landing):
        /// the list gets every event again, as from the store.
        func change(_ id: String, _ edit: (inout FeedItem) -> Void) {
            guard let index = items.firstIndex(where: { $0.id == id }) else { return }
            edit(&items[index])
            list.update(items: items, header: AnyView(EmptyView()), signature: AnyHashable(0), headerContent: AnyHashable(0))
        }

        /// The store changes every event in `ids` in one update (a workspace or a tab renamed: each of its events
        /// gets a new key).
        func change(every ids: Set<String>, _ edit: (inout FeedItem) -> Void) {
            for index in items.indices where ids.contains(items[index].id) { edit(&items[index]) }
            list.update(items: items, header: AnyView(EmptyView()), signature: AnyHashable(0), headerContent: AnyHashable(0))
        }

        /// The height of the list's visible area (between its bars and its bottom inset: the keyboard's top).
        var visibleHeight: CGFloat { table.bounds.height - table.adjustedContentInset.top - table.adjustedContentInset.bottom }

        func indexPath(_ id: String) -> IndexPath { IndexPath(row: ids.firstIndex(of: id)!, section: 1) }
        /// The row's top on screen, relative to the visible top (negative: above it, under the bar).
        func top(_ id: String) -> CGFloat { table.rectForRow(at: indexPath(id)).minY - table.contentOffset.y - table.adjustedContentInset.top }
        func height(_ id: String) -> CGFloat { table.rectForRow(at: indexPath(id)).height }
        /// The row's top as the reader sees it now, mid-animation too: the row's and the list's presentation
        /// layers (the model values when nothing animates). Nil when the row has no cell on screen (none, or
        /// one the table keeps hidden off screen).
        func shownTop(_ id: String) -> CGFloat? {
            guard let cell = table.cellForRow(at: indexPath(id)), !cell.isHidden else { return nil }
            let row = cell.layer.presentation()?.frame ?? cell.frame
            let origin = table.layer.presentation()?.bounds.minY ?? table.bounds.minY
            return row.minY - origin - table.adjustedContentInset.top
        }
        func next(_ id: String) -> String { ids[ids.firstIndex(of: id)! + 1] }
        func layout(_ id: String) -> FeedRowLayout? { (table.cellForRow(at: indexPath(id)) as? FeedRowCell)?.layout }
        /// The list's DEBUG trace (what moved it), oldest first.
        var trace: [String] { (table.accessibilityValue ?? "").split(separator: "\n").map(String.init) }

        /// Layout passes until nothing is pending (``FeedListController/hasPendingWork``: held web heights and a
        /// settle batch being laid out too) and the table's animations (Show more's) have ended; `sample` runs after each.
        func settle(_ minimum: Duration = .milliseconds(600), sample: () -> Void = {}) async {
            let start = ContinuousClock.now
            var quiet = 0
            var deadline = AwakeDeadline(.seconds(60))
            while quiet < 4 || ContinuousClock.now - start < minimum {
                window.layoutIfNeeded()
                sample()
                try? await Task.sleep(for: .milliseconds(16)) // test: one display frame for the list to lay out
                quiet = list.hasPendingWork ? 0 : quiet + 1
                if !deadline.hasTimeLeft() { break }
            }
        }

        /// Waits until row `id`'s own web body has drawn and its height is in the row: a row on screen takes a web
        /// view once the Feed is still (#69446), and its measurement could land after a height a test gave the row,
        /// replacing it mid-check (ios-fast at `c6362569`: the row ended 1 pt from where it began). Bounded: a run
        /// whose row gets no web view goes on.
        func settleWebBody(_ id: String) async {
            let start = ContinuousClock.now
            var stable = 0
            var last: CGFloat?
            while stable < 8, ContinuousClock.now - start < .seconds(10) {
                await settle(.milliseconds(50))
                let drawn = table.cellForRow(at: indexPath(id)).flatMap(Self.webBody)?.drawnBodyHeight
                let laidIn = drawn.map { abs((layout(id)?.body.fullHeight ?? 0) - $0) <= 0.5 } ?? false
                stable = laidIn && drawn == last && list.heldHeightCount == 0 ? stable + 1 : 0
                last = drawn
            }
        }

        static func webBody(_ view: UIView) -> WebMarkdownUIView? {
            view as? WebMarkdownUIView ?? view.subviews.lazy.compactMap(webBody).first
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

    /// `longBody`: Show more's row has a body several screens long.
    static func host(longBody: Bool = false) -> Host {
        var items = items()
        if longBody, let index = items.firstIndex(where: { $0.id == long }) {
            items[index].markdown = (1...60).map { "Paragraph \($0) of a long answer: the pricing page now fits a small phone in dark mode too." }
                .joined(separator: "\n\n")
        }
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

    // MARK: A reply's lines, however fast they come

    /// How a reply's lines come.
    enum Lines: String, CaseIterable, CustomStringConvertible {
        /// A line at a time, each after the last one's table update ended (a person typing).
        case spaced = "a line at a time"
        /// All in one run-loop turn (a held Return, a burst of keys on a busy main queue).
        case oneTurn = "lines in one turn"
        /// Each in the next run-loop pass, ahead of the last line's update end.
        case aheadOfTheUpdate = "lines ahead of the last one's update end"
        /// One each display frame.
        case eachFrame = "a line each frame"
        /// Each frame while another row's Show more animates (a line's update starts inside one in flight).
        case inAnAnimation = "lines while another row animates"
        /// Three lines at once (a pasted draft).
        case pasted = "a pasted draft"
        /// A line at a time on the list's last row, at the list's end (the move may pass the list's old end).
        case atTheEnd = "lines on the last row at the list's end"
        /// A line, then a pasted draft, in one run-loop turn.
        case lineThenPaste = "a line, then a paste, in one turn"
        /// Three lines at once on the list's last row, at the list's end: the field grows past the list's old
        /// end by more than the room below it (the row's footer).
        case pastedAtTheEnd = "a pasted draft on the last row at the list's end"
        /// Four lines at once there.
        case fiveLinesPastedAtTheEnd = "five pasted lines on the last row at the list's end"
        /// On the list's last row at its end.
        var atTheListsEnd: Bool { self == .atTheEnd || self == .pastedAtTheEnd || self == .fiveLinesPastedAtTheEnd }
        var description: String { rawValue }
    }

    /// A reply open on a row low on the screen, its field just above the keyboard, gains three lines in
    /// each timing (``Lines``). Every frame committed or shown (the list's frame recorder) has the field
    /// whole above the keyboard and the row's text never going down (the field grows under it; the list
    /// moves up for it). Before the reveal moved into the row's update, lines that came before the last
    /// line's update ended committed a frame with the field 30 pt under the keyboard's top: reading the
    /// row's cell ended the update in flight and put back the offset it began with, undoing the new line's
    /// move, and the next turn's update end moved the list again.
    @Test(arguments: Lines.allCases)
    func aReplysLinesNeverShowItsFieldUnderTheKeyboard(_ lines: Lines) async {
        let host = Self.host()
        defer { host.close() }
        await host.settle()
        host.list.setBottomRoom(68)
        let keyboard = Self.raiseKeyboard(host)
        await host.settle()
        let id = lines.atTheListsEnd ? host.ids.last! : Self.reply
        if lines.atTheListsEnd {
            host.list.scrollTo(id: id, animated: false)
            await host.settle(.milliseconds(100))
        }
        host.list.rowToggleReply(id)
        host.window.endEditing(true)
        await host.settle()
        host.list.rowReplyDraft(id, "one")
        await host.settle()
        if lines.atTheListsEnd {
            // The list at its end, the last row's field just above the keyboard.
            let table = host.table
            table.contentOffset.y = max(-table.adjustedContentInset.top, table.contentSize.height + table.adjustedContentInset.bottom - table.bounds.height)
        } else {
            // The row's field just above the keyboard: each line has to move the list.
            guard let field = host.layout(id)?.composer else { Issue.record("no reply field"); return }
            let row = host.table.rectForRow(at: host.indexPath(id))
            let top = host.table.superview!.convert(host.table.frame.origin, to: host.window).y
            host.table.contentOffset.y = row.minY + field.maxY + top - (keyboard.minY - 12)
        }
        await host.settle()
        host.list.recordShownFrames()
        await Self.frames(3)
        let traced = Set(host.trace)
        // The table's layout passes (``FeedListController/keepReader(during:)`` counts each).
        let passes = host.list.layoutPasses
        let drafts = ["one\ntwo", "one\ntwo\nthree", "one\ntwo\nthree\nfour"]
        switch lines {
        case .spaced, .atTheEnd:
            for text in drafts { host.list.rowReplyDraft(id, text); await host.settle(.milliseconds(100)) }
        case .oneTurn:
            for text in drafts { host.list.rowReplyDraft(id, text) }
        case .aheadOfTheUpdate:
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                host.list.rowReplyDraft(id, drafts[0])
                RunLoop.main.perform(inModes: [.common]) {
                    MainActor.assumeIsolated {
                        host.list.rowReplyDraft(id, drafts[1])
                        RunLoop.main.perform(inModes: [.common]) {
                            MainActor.assumeIsolated { host.list.rowReplyDraft(id, drafts[2]); done.resume() }
                        }
                    }
                }
            }
        case .eachFrame:
            for text in drafts { host.list.rowReplyDraft(id, text); await Self.frames(1) }
        case .inAnAnimation:
            host.list.rowToggleExpanded(Self.long)
            for text in drafts { host.list.rowReplyDraft(id, text); await Self.frames(1) }
        case .pasted:
            host.list.rowReplyDraft(id, drafts[2])
        case .lineThenPaste:
            host.list.rowReplyDraft(id, drafts[0])
            host.list.rowReplyDraft(id, drafts[2])
        case .pastedAtTheEnd:
            host.list.rowReplyDraft(id, drafts[2])
        case .fiveLinesPastedAtTheEnd:
            host.list.rowReplyDraft(id, drafts[2] + "\nfive")
        }
        await host.settle()
        await Self.frames(3)
        let moves = host.trace.filter { !traced.contains($0) }
        let shown = moves.filter { $0.contains(" shown \(id) ") }
        let state = "\(lines): layout passes \(host.list.layoutPasses - passes); trace \(moves)"
        #expect(!shown.isEmpty, "\(state): no frame recorded")
        var lastRow: Int?
        for line in shown {
            guard let frame = Self.shownFrame(line) else { continue }
            if let top = frame.keyboard {
                #expect(frame.fieldBottom <= top, "\(lines): a frame shows the field \(frame.fieldBottom - top) pt under the keyboard: \(line) (\(state))")
            }
            if let lastRow {
                #expect(frame.row <= lastRow, "\(lines): a frame shows the row's text going down \(frame.row - lastRow) pt: \(line) (\(state))")
            }
            lastRow = frame.row
        }
        let field = host.layout(id)?.composer?.height ?? 0
        #expect(field > 80, "\(state): the field did not grow (\(field) pt)")
        if let composer = host.layout(id)?.composer {
            let row = host.table.rectForRow(at: host.indexPath(id))
            let bottom = host.table.convert(CGRect(x: 0, y: row.minY + composer.maxY, width: 1, height: 1), to: host.window).minY
            #expect(bottom <= keyboard.minY - FeedReplyReveal.gap + 0.5,
                    "\(lines): settled, the field's bottom is \(bottom - keyboard.minY) pt from the keyboard's top (\(state))")
        }
        let replyMoves = moves.filter { $0.contains(" reply ") }
        print("FEEDLINES \(lines.rawValue): layout passes \(host.list.layoutPasses - passes), list moves \(replyMoves.count): \(replyMoves + shown)")
    }

    /// Reply on a row low on the screen with Reduce Motion on (the row's update made at once) and the
    /// keyboard's frame coming before that update ends, as a device can post it when the field takes focus:
    /// the list moves once for the field, and no frame shows the row going back down. The update's end puts
    /// back the offset it began with, so a move made for the keyboard before then was undone and made again
    /// (review r7 M2).
    @Test func replyWithReduceMotionAndAnEarlyKeyboardMovesTheListOnce() async {
        let host = Self.host()
        defer { host.close() }
        await host.settle()
        host.list.setBottomRoom(68)
        host.list.reducesMotion = { true }
        let id = Self.reply
        await host.place(id, above: 0)
        // The row's footer (where its field opens) 20 pt under where the keyboard's top will be.
        let keyboardTop = UIScreen.main.bounds.maxY - 336
        let tableTop = host.table.superview!.convert(host.table.frame.origin, to: host.window).y
        host.table.contentOffset.y = host.table.rectForRow(at: host.indexPath(id)).maxY + tableTop - (keyboardTop + 20)
        await host.settle()
        host.list.recordShownFrames()
        await Self.frames(3)
        let traced = Set(host.trace)
        host.list.rowToggleReply(id)
        host.window.endEditing(true)
        let keyboard = Self.raiseKeyboard(host, duration: 0.25)
        await host.settle()
        await Self.frames(3)
        let moves = host.trace.filter { !traced.contains($0) }
        let state = "trace \(moves)"
        let replyMoves = moves.filter { $0.contains(" reply \(id) (") }
        #expect(replyMoves.count == 1, "the list moved \(replyMoves.count) times for the field, not once (\(state))")
        let shown = moves.filter { $0.contains(" shown \(id) ") }
        #expect(!shown.isEmpty, "no frame recorded (\(state))")
        // Each series on its own: what each turn committed (where the move ends) and what each display frame
        // showed (the move on its way, the keyboard's animation).
        for kind in [" (commit)", " (frame)"] {
            var lastRow: Int?
            for line in shown where line.hasSuffix(kind) {
                guard let frame = Self.shownFrame(line) else { continue }
                if let lastRow {
                    #expect(frame.row <= lastRow, "a frame shows the row going down \(frame.row - lastRow) pt: \(line) (\(state))")
                }
                lastRow = frame.row
            }
        }
        if let composer = host.layout(id)?.composer {
            let row = host.table.rectForRow(at: host.indexPath(id))
            let bottom = host.table.convert(CGRect(x: 0, y: row.minY + composer.maxY, width: 1, height: 1), to: host.window).minY
            #expect(bottom <= keyboard.minY - FeedReplyReveal.gap + 0.5,
                    "settled, the field's bottom is \(bottom - keyboard.minY) pt from the keyboard's top (\(state))")
        } else {
            Issue.record("no reply field (\(state))")
        }
        print("FEEDREDUCEMOTION list moves \(replyMoves.count): \(replyMoves + shown)")
    }

    /// A `shown` trace line's row top, field bottom and keyboard top.
    static func shownFrame(_ line: String) -> (row: Int, fieldBottom: Int, keyboard: Int?)? {
        let words = line.split(separator: " ").map(String.init)
        func after(_ key: String) -> String? { words.firstIndex(of: key).flatMap { $0 + 1 < words.count ? words[$0 + 1] : nil } }
        guard let row = after("row").flatMap(Int.init), let bottom = after("field")?.split(separator: "-").last.flatMap({ Int($0) }) else { return nil }
        return (row, bottom, after("keyboard").flatMap(Int.init))
    }

    /// Posts a docked keyboard's frame (336 pt, no animation unless `duration`) to `host`'s list, as the keyboard
    /// does when it rises.
    @discardableResult static func raiseKeyboard(_ host: Host, duration: Double = 0) -> CGRect {
        let screen = UIScreen.main.bounds
        let keyboard = CGRect(x: 0, y: screen.maxY - 336, width: screen.width, height: 336)
        host.keyboardCenter.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil, userInfo: [
            UIResponder.keyboardFrameEndUserInfoKey: NSValue(cgRect: keyboard),
            UIResponder.keyboardAnimationDurationUserInfoKey: duration,
            UIResponder.keyboardAnimationCurveUserInfoKey: 7,
        ])
        return keyboard
    }

    /// Waits `count` display frames.
    static func frames(_ count: Int) async {
        for _ in 0..<count {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                let link = CADisplayLink(target: FrameTick(done), selector: #selector(FrameTick.frame(_:)))
                link.add(to: .main, forMode: .common)
            }
        }
    }

    /// A line and Send in one run-loop turn (Send tapped while the line's table update is in flight): the
    /// row's text never goes down on any frame committed or shown, the field shows whole above the keyboard
    /// while it is open, and once the reply closes the row stays where its last line left it.
    @Test func aLineAndSendInOneTurnNeverMoveTheRowDown() async {
        let host = Self.host()
        let route = FeedRouting.shared.sendPrompt
        defer { host.close(); FeedRouting.shared.sendPrompt = route }
        let summary = AgentSessionSummary(id: "s", name: "S", harness: "codex", agentName: "Codex", cwd: "~", workspaceTitle: "w", macName: "m")
        let chat = AgentChatStore(source: StartingAgentSource(summary: summary))
        FeedRouting.shared.sendPrompt = { _, _ in .sent(chat) }
        await host.settle()
        host.list.setBottomRoom(68)
        let keyboard = Self.raiseKeyboard(host)
        await host.settle()
        let id = Self.reply
        host.list.rowToggleReply(id)
        host.window.endEditing(true)
        await host.settle()
        host.list.rowReplyDraft(id, "one")
        await host.settle()
        guard let field = host.layout(id)?.composer else { Issue.record("no reply field"); return }
        let row = host.table.rectForRow(at: host.indexPath(id))
        let top = host.table.superview!.convert(host.table.frame.origin, to: host.window).y
        host.table.contentOffset.y = row.minY + field.maxY + top - (keyboard.minY - 12)
        await host.settle()
        host.list.recordShownFrames()
        let traced = Set(host.trace)
        var tops: [(CGFloat, String)] = []
        let sampler = FrameSampler { committed in
            guard let shown = committed ? host.top(id) : host.shownTop(id) else { return }
            if tops.last.map({ abs($0.0 - shown) > 0.25 }) ?? true { tops.append((shown, committed ? "commit" : "frame")) }
        }
        await Self.frames(2)
        let start = host.top(id)
        host.list.rowReplyDraft(id, "one\ntwo")
        host.list.rowSendReply(id)
        await host.settle()
        await Self.frames(3)
        sampler.stop()
        let moves = host.trace.filter { !traced.contains($0) }
        let state = "start \(start), tops \(tops.map { "\(Int($0.0)) (\($0.1))" }), trace \(moves)"
        #expect(host.layout(id)?.composer == nil, "the reply did not close (\(state))")
        var last = start
        for (shown, when) in tops {
            #expect(shown <= last + 0.5, "a \(when) shows the row's text going down \(shown - last) pt (\(state))")
            last = shown
        }
        for line in moves where line.contains(" shown \(id) ") {
            guard let frame = Self.shownFrame(line), let top = frame.keyboard else { continue }
            #expect(frame.fieldBottom <= top, "a frame shows the field \(frame.fieldBottom - top) pt under the keyboard: \(line) (\(state))")
        }
        #expect(!moves.contains { $0.contains(" restore ") }, "the list moved for another row (\(state))")
    }

    // MARK: Changes above the screen

    /// The store resolves a permission whose row is all above the screen (the Mac answered it): its card
    /// shrinks above the reader, and nothing on screen moves, on any pass.
    @Test func aStoreChangeAboveTheScreenMovesNothingOnScreen() async {
        let host = Self.host()
        defer { host.close() }
        await host.settle()
        await host.place(Self.command, above: 0)
        await host.place(Self.command, above: host.height(Self.command) + 20)
        await Self.check(host, Self.command, "a permission above the screen is resolved", holds: .nextRowTop) {
            host.change(Self.command) { $0.resolution = "Allowed once" }
        }
    }

    /// The store resolves a permission whose card is above the visible top while the row's footer is on screen
    /// (the first row on screen): the change starts above the screen, so the row after it stays.
    @Test func aStoreChangeStartingAboveTheScreenKeepsTheRowAfterIt() async {
        let host = Self.host()
        defer { host.close() }
        await host.settle()
        await host.place(Self.command, above: 0)
        guard let card = host.layout(Self.command)?.answer.frames.map(\.maxY).max() else { Issue.record("no card"); return }
        #expect(host.height(Self.command) > card + 30, "the row (\(host.height(Self.command)) pt) leaves no footer below its card (\(card))")
        await host.place(Self.command, above: card + 4)
        await Self.check(host, Self.command, "a permission whose card is above the screen is resolved", holds: .nextRowTop) {
            host.change(Self.command) { $0.resolution = "Allowed once" }
        }
    }

    /// The store resolves a permission more than a screen above the reader: every changed row is laid out
    /// before the change shows (FEED-15), so the list gives the table the row's new height, never its old
    /// height, and the reader's row stays where it is.
    @Test func aStoreChangeFarAboveGivesTheRowItsNewHeight() async {
        let host = Self.host()
        defer { host.close() }
        await host.settle()
        let far = "stress-2", kept = "stress-16"
        await host.place(far, above: 0)
        let height = host.height(far)
        await host.place(kept, above: 10)
        // The reader's row draws its math in a web body, measured once the row is on screen and the Feed is
        // still. Under a whole kit's load that measurement landed inside the check (2026-12-06: the row went
        // 305 -> 279 pt and its top moved the same 26 pt), and it counted as the far change's move. Wait for
        // it, then cut the row by the top edge again, as the web body tests do.
        await host.settleWebBody(kept)
        await host.place(kept, above: 10)
        await host.settleWebBody(kept)
        #expect(host.top(far) < -2 * host.table.bounds.height, "the row (\(host.top(far))) is not more than a screen above")
        await Self.check(host, kept, "a permission far above is resolved", holds: .rowTop, resizes: false) {
            host.change(far) { $0.resolution = "Allowed once" }
        }
        // The height the list gives the table for the row above the reader (read from the list, not the
        // table: asking the table for the row's frame lays it out), then the row's height laid out.
        let given = host.list.tableView(host.table, heightForRowAt: host.indexPath(far))
        await host.place(far, above: 0)
        #expect(abs(host.height(far) - height) > 10, "the far row's height did not change (\(height))")
        #expect(abs(given - host.height(far)) <= 0.5,
                "above the reader the list gave the row \(given) pt, not its new height \(host.height(far)) (it was \(height))")
    }

    /// A workspace renamed while the reader is far down the list (a terminal title, a reconnect's ledger read
    /// again: every event of it gets a new key): the changed rows above the screen are laid out before the change
    /// shows, and the reader's row stays where it is.
    @Test func aRenameAboveTheReaderKeepsTheReadersRow() async {
        let items = (0..<300).map { index in
            var item = FeedStore.stressItem(index: index % 20, now: Self.now.addingTimeInterval(-Double(index) * 37))
            item.id = "row-\(index)"
            item.tabID = "tab-\(index)"
            item.workspaceTitle = "web"
            item.opensTerminal = false
            return item
        }
        let host = Host(items)
        defer { host.close() }
        await host.settle()
        let kept = "row-260"
        await host.place(kept, above: 10)
        let renamed = Set(host.ids.prefix(264))
        await Self.check(host, kept, "a workspace above the reader is renamed", holds: .rowTop, resizes: false) {
            host.change(every: renamed) { $0.workspaceTitle = "site" }
        }
    }

    /// Show less of a body several screens long, read past its new end, the row filling the screen (no
    /// other row on it to keep): the row after it stays where it is, so Show more comes back where Show
    /// less was. `keyboard`: the keyboard is up (less of the row shows).
    @Test(arguments: [false, true])
    func showLessOfARowFillingTheScreenKeepsTheRowAfterIt(keyboard: Bool) async {
        let host = Self.host(longBody: true)
        defer { host.close() }
        await host.settle()
        if keyboard {
            host.list.setBottomRoom(68)
            Self.raiseKeyboard(host)
            await host.settle()
        }
        await host.place(Self.long, above: 0)
        let cap = host.layout(Self.long)?.body.frame.maxY ?? 0
        host.list.rowToggleExpanded(Self.long)
        await host.settle()
        // The row after it just past the list's bounds (below the keyboard's or the bar's area too): the
        // table shows no other row.
        let table = host.table
        let above = host.height(Self.long) + table.adjustedContentInset.top - table.bounds.height - 20
        #expect(above > cap + 40, "the open row (\(host.height(Self.long)) pt) does not fill the list past its new end (\(cap))")
        await host.place(Self.long, above: above)
        let shown = (table.indexPathsForVisibleRows ?? []).filter { $0.section == 1 }
        #expect(shown == [host.indexPath(Self.long)], "the list shows other rows too: \(shown)")
        await Self.check(host, Self.long, "Show less of a row filling the screen", holds: .nextRowTop) { host.list.rowToggleExpanded(Self.long) }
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

    /// A web body measured in the row the top edge cuts (a row changing on its own, not by the person): the row
    /// being read keeps its place, by the apply's rule (``FeedListController/readerRow(changing:)``, #70023): the
    /// first row whose top is on screen, the cut row growing or shrinking above it; the cut row itself when it
    /// fills the screen.
    @Test func aWebBodyMeasuredKeepsTheRowBeingRead() async {
        let host = Self.host()
        defer { host.close() }
        await host.settle()
        await host.place(Self.math, above: 20)
        await host.settleWebBody(Self.math)
        // Its first measurement went in with the row after it kept (the top edge cut this one): a body drawn
        // shorter than its stand-in brought its top on screen (6 pt under the bar on an iPhone 17 Pro, iOS 27.0).
        // Cut by the top edge again.
        await host.place(Self.math, above: 20)
        await host.settleWebBody(Self.math)
        #expect(host.top(Self.math) < -10, "the row (top \(host.top(Self.math))) is not cut by the top edge")
        let shown = host.layout(Self.math)?.body.frame.height ?? 0
        let holds: Holds = host.top(host.next(Self.math)) < host.visibleHeight - 0.5 ? .nextRowTop : .rowTop
        await Self.check(host, Self.math, "the web body is measured taller", holds: holds) { host.list.rowWebHeight(Self.math, shown + 120) }
        await Self.check(host, Self.math, "the web body is measured shorter", holds: holds) { host.list.rowWebHeight(Self.math, shown + 30) }
    }

    /// A web body whose end is above the screen (the reader is below it, at the row's footer): nothing on
    /// screen moves when it is measured.
    @Test func aWebBodyAboveTheScreenMovesNothingOnScreen() async {
        let host = Self.host()
        defer { host.close() }
        await host.settle()
        await host.place(Self.math, above: 0)
        await host.settleWebBody(Self.math)
        let body = host.layout(Self.math)?.body.frame ?? .zero
        let above = body.maxY + 20
        #expect(host.height(Self.math) > above + 20, "the row (\(host.height(Self.math)) pt) is too short to leave its footer on screen")
        await host.place(Self.math, above: above)
        await host.settleWebBody(Self.math)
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

    // MARK: The keyboard's inset

    /// The keyboard goes down where the host gave it as safe area: the host takes that area back just before
    /// the keyboard's frame comes, in the same turn. The list's bottom inset goes once, to the New Task room.
    /// Before, it went first to the keyboard's height above the bars (0 -> 252 -> 68 on an iPhone 17 Pro).
    @Test func theKeyboardGoingDownSetsTheListsInsetOnce() async {
        let host = Self.host()
        defer { host.close() }
        await host.settle()
        host.list.setBottomRoom(68)
        let keyboard = Self.raiseKeyboard(host)
        let root = host.window.rootViewController!
        root.additionalSafeAreaInsets.bottom = keyboard.height - host.window.safeAreaInsets.bottom
        await host.settle(.milliseconds(100))
        #expect(host.table.contentInset.bottom <= 0.5, "with the keyboard as safe area the list's own inset is \(host.table.contentInset.bottom)")
        let traced = Set(host.trace)
        root.additionalSafeAreaInsets.bottom = 0
        host.window.layoutIfNeeded()
        let screen = UIScreen.main.bounds
        host.keyboardCenter.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil, userInfo: [
            UIResponder.keyboardFrameEndUserInfoKey: NSValue(cgRect: CGRect(x: 0, y: screen.maxY, width: screen.width, height: keyboard.height)),
            UIResponder.keyboardAnimationDurationUserInfoKey: 0.0,
            UIResponder.keyboardAnimationCurveUserInfoKey: 7,
        ])
        await host.settle(.milliseconds(100))
        let insets = host.trace.filter { !traced.contains($0) && $0.contains(" bottom inset ") }
        #expect(abs(host.table.contentInset.bottom - 68) <= 0.5, "the inset is \(host.table.contentInset.bottom), not the room (68)")
        #expect(insets.count == 1, "the list's inset went through \(insets) on the way to the room")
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
            host.keyboardCenter.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil, userInfo: [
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
/// Calls `sample` with what each run-loop turn committed (just after Core Animation's commit: `true`) and on
/// every display frame (`false`, for the layers' presentation) until stopped.
@MainActor final class FrameSampler: NSObject {
    private let sample: (Bool) -> Void
    private var link: CADisplayLink?
    private var observer: CFRunLoopObserver?

    init(_ sample: @escaping (Bool) -> Void) {
        self.sample = sample
        super.init()
        let link = CADisplayLink(target: self, selector: #selector(frame(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_000_001) { _, _ in
            MainActor.assumeIsolated { sample(true) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }

    @objc private func frame(_ link: CADisplayLink) { sample(false) }

    func stop() {
        link?.invalidate()
        link = nil
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil
    }
}

/// One display frame's callback: resumes its waiter once and stops its link.
@MainActor final class FrameTick: NSObject {
    private var done: CheckedContinuation<Void, Never>?
    init(_ done: CheckedContinuation<Void, Never>) { self.done = done }
    @objc func frame(_ link: CADisplayLink) {
        link.invalidate()
        done?.resume()
        done = nil
    }
}
#endif
