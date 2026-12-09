import AppKit
@testable import CmuxHomeCore
import Foundation
import Testing
@testable import MessagesLabHome

/// A long message's fold is one per message (`LongTextFold`), and two Home panes can show one chat. A band click
/// ("Show all N lines", "Show less") in one pane changed the fold, but only that pane laid its rows out again: the
/// other pane's transcript row and its open thread copy kept the old height (and drew the new fold in it). And a pane
/// that is not shown (another tab) derived its open thread's rows again on every long-text scan or measurement that
/// landed, for nobody to see. The real view over a real `HomeStore` (`HomeChatRig`), with a second pane over the same
/// store, as two panes on one chat.
@MainActor @Suite(.serialized) struct HomeLongTextFoldPanesTests {
    static let lines = 265

    static func longText(salt: String) -> String {
        (1...lines).map { "\(HomeChatRig.tag) \($0 == 1 ? salt : "")Speaker \($0 % 2 + 1): line \($0) of the fold notes Hgjpqy" }.joined(separator: "\n")
    }

    /// A second pane over the rig's store: its own window and view, frames run by hand (no display link offscreen).
    final class Pane {
        let window: NSWindow
        let view: MessagesLabHomeView
        private final class Held { var work: [() -> Void] = [] }
        private let held = Held()

        @MainActor init(_ r: HomeChatRig, height: CGFloat = 900) {
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: height), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            view = MessagesLabHomeView(store: r.store, conversation: HomeChatRig.conversation, me: r.me, wake: HomeChatRig.NoWake(), replies: .streaming)
            view.frame = NSRect(x: 0, y: 0, width: 700, height: height)
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            view.controller.nextFrame = { [held] f in held.work.append(f) }
        }

        @MainActor func frame() {
            let w = held.work
            held.work = []
            w.forEach { $0() }
            view.projection.refresh()
            window.contentView?.layoutSubtreeIfNeeded()
            CATransaction.flush()
        }

        @MainActor func stop() {
            view.stop()
            window.close()
        }
    }

    /// My long message (a salt of its own: a fresh text) with two Chief replies in its thread, sent from the rig's pane
    /// (a local bubble there; another pane gets it from the store). Returns the rig and the text.
    private func rig() async throws -> (HomeChatRig, String) {
        let r = try await HomeChatRig(history: 6)
        let text = Self.longText(salt: "fold \(UUID().uuidString) ")
        await r.send(text)
        await HomeChatRig.until { [store = r.store] in
            store.transcript(for: HomeChatRig.conversation).contains { $0.plainText == text && $0.messageID != nil }
        }
        let root = try #require(r.store.transcript(for: HomeChatRig.conversation).first { $0.plainText == text }?.messageID)
        for n in 1...2 {
            #expect(await r.post([.text("\(HomeChatRig.tag) Chief reply \(n) to the fold notes")], key: IdempotencyKey("fold-reply-\(n)-\(UUID().uuidString)"), threadRoot: root))
        }
        for _ in 0..<4 { r.frame() }
        return (r, text)
    }

    /// The long message's id in a pane.
    private func messageID(_ demo: MessagesWindowView, _ text: String) throws -> ID {
        try #require(demo.store.state.conversation.messages.first {
            $0.parts.contains { if case let .text(t, _) = $0 { t == text } else { false } }
        }?.id, "the pane has no message with the long text")
    }

    private func drain(_ frames: () -> Void) async {
        LongTextLayout.measureQueue.waitUntilAllOperationsAreFinished()
        for _ in 0..<4 { await Task.yield(); frames() }
    }

    private static func shows(_ spec: RowSpec, _ text: String) -> Bool {
        if case let .part(p) = spec.kind, case let .text(t, _) = p.part, t == text, TiledBubble.applies(spec) { true } else { false }
    }

    /// The long message's transcript row (its spec), in a pane.
    private func transcriptRow(_ demo: MessagesWindowView, _ text: String) -> RowSpec? {
        demo.model.rows.first { Self.shows($0.spec, text) }?.spec
    }

    /// The long message's copy in a pane's open thread view (its spec).
    private func threadRow(_ demo: MessagesWindowView, _ text: String) -> RowSpec? {
        demo.threadSpecs.first { Self.shows($0, text) }
    }

    /// The height the message's row takes now (its fold as `LongTextFold` holds it).
    private func expectedHeight(_ spec: RowSpec, scale: CGFloat) -> CGFloat {
        guard case let .part(p) = spec.kind, case let .text(t, _) = p.part else { return -1 }
        return LongTextStore.shared.size(t, width: spec.width, message: p.ref.messageId, markdown: p.markdownFormat, scale: scale).height
    }

    /// Opens the long message's thread in a pane with a click on its "N Replies" words.
    private func openThread(_ view: MessagesLabHomeView, frames: () -> Void, text: String) throws -> MessagesWindowView {
        let demo = try #require(view.controller.demo)
        let root = try messageID(demo, text)
        var spot: CGPoint?
        for case let cell as RowCell in demo.collection.visibleCells {
            guard let spec = cell.spec, case let .replies(_, ref, _) = spec.kind, ref.messageId == root else { continue }
            let f = cell.convert(cell.bounds, to: demo)
            search: for y in stride(from: f.minY, to: f.maxY, by: 2) {
                for x in stride(from: f.minX, to: f.maxX, by: 2) where demo.repliesHit(CGPoint(x: x, y: y))?.messageId == root {
                    spot = CGPoint(x: x, y: y); break search
                }
            }
        }
        view.controller.clicked(try #require(spot, "the long message shows no \"N Replies\" to click"))
        for _ in 0..<4 { frames() }
        try #require(demo.threadOpen && threadRow(demo, text) != nil, "a click on \"2 Replies\" did not open the long message's thread")
        return demo
    }

    /// A point on the long message's band in a pane's transcript (its tiled cell's band, the transcript band handler's).
    private func transcriptBand(_ demo: MessagesWindowView, _ text: String) throws -> CGPoint {
        for case let cell as RowCell in demo.collection.visibleCells {
            guard let spec = cell.spec, Self.shows(spec, text), let t = cell.tiled, t.folded else { continue }
            let r = cell.convert(t.bandRect, to: demo)
            return CGPoint(x: r.midX, y: r.midY)
        }
        throw TestError.noBand
    }

    enum TestError: Error { case noBand }

    // MARK: A fold changed in one pane

    /// Pane A's transcript band expands the message: pane B's transcript row takes the expanded height too.
    @Test func aTranscriptBandClickExpandsTheMessageInEveryPane() async throws {
        let (r, text) = try await rig()
        defer { r.stop() }
        let b = Pane(r)
        defer { b.stop() }
        await drain { r.frame(); b.frame() }
        let demoA = try #require(r.view.controller.demo), demoB = try #require(b.view.controller.demo)
        let idA = try messageID(demoA, text)
        defer { LongTextFold.collapse(idA) }
        let before = try #require(transcriptRow(demoB, text)).height
        // The pane that sent it and the other pane name it by one id (the fold is one per id).
        let idB = try messageID(demoB, text)
        print("HomeLongTextFoldPanesTests: the message's id in pane A: \(idA); in pane B: \(idB)")
        #expect(idA == idB, "the sending pane names the message \(idA), the other pane \(idB)")
        // (A Bool first: `#expect` on the call itself reflects the whole view to print it.)
        let took = demoA.longTextBandHit(try transcriptBand(demoA, text))
        #expect(took, "pane A's band took no click")
        await drain { r.frame(); b.frame() }
        let a = try #require(transcriptRow(demoA, text)), inB = try #require(transcriptRow(demoB, text))
        #expect(a.height > before + 100, "pane A's row did not expand (\(before) to \(a.height))")
        #expect(abs(inB.height - expectedHeight(inB, scale: demoB.renderScale)) < 0.5,
                "pane B's row kept \(inB.height) pt after pane A expanded the message (expanded: \(expectedHeight(inB, scale: demoB.renderScale)))")
    }

    /// Pane A's transcript band expands the message while pane B has its thread open: B's thread copy takes the
    /// expanded height (its rows are derived again).
    @Test func aTranscriptBandClickExpandsTheThreadCopyInAnotherPane() async throws {
        let pin = MessagesLabHomeView.reduceMotionOverride
        MessagesLabHomeView.reduceMotionOverride = true // no open flight: a fold change while it flies waits for its end
        defer { MessagesLabHomeView.reduceMotionOverride = pin }
        let (r, text) = try await rig()
        defer { r.stop() }
        let b = Pane(r)
        defer { b.stop() }
        await drain { r.frame(); b.frame() }
        let demoB = try openThread(b.view, frames: { b.frame() }, text: text)
        await drain { r.frame(); b.frame() }
        let demoA = try #require(r.view.controller.demo)
        let idA = try messageID(demoA, text)
        defer { LongTextFold.collapse(idA) }
        let before = try #require(threadRow(demoB, text)).height
        // (A Bool first: `#expect` on the call itself reflects the whole view to print it.)
        let took = demoA.longTextBandHit(try transcriptBand(demoA, text))
        #expect(took, "pane A's band took no click")
        await drain { r.frame(); b.frame() }
        let copy = try #require(threadRow(demoB, text))
        #expect(copy.height > before + 100 && abs(copy.height - expectedHeight(copy, scale: demoB.renderScale)) < 0.5,
                "pane B's thread copy kept \(copy.height) pt (it was \(before)) after pane A expanded the message")
    }

    /// Pane A's thread band ("Show all N lines" in its open thread view) expands the message: pane B's transcript row
    /// follows (the other entry point of a fold change).
    @Test func aThreadBandClickExpandsTheMessageInAnotherPane() async throws {
        let (r, text) = try await rig()
        defer { r.stop() }
        let b = Pane(r)
        defer { b.stop() }
        let demoA = try openThread(r.view, frames: { r.frame() }, text: text)
        let idA = try messageID(demoA, text)
        defer { LongTextFold.collapse(idA) }
        await drain { r.frame(); b.frame() }
        let demoB = try #require(b.view.controller.demo)
        let idB = try messageID(demoB, text)
        let copy = try #require(threadRow(demoA, text))
        let v = try #require(zip(demoA.threadViews, demoA.threadSpecs).first { $0.1.key == copy.key }?.0)
        guard case let .part(row) = copy.kind else { Issue.record("the thread copy is not a part row"); return }
        let band = try #require(TiledBubble.wholeBand(copy, row: row, body: RowDraw.bodyRect(copy)))
        _ = demoA.scrollThread(by: demoA.threadArea.midY - (v.frame.minY + band.rect.midY))
        let took = demoA.threadLongTextBandHit(CGPoint(x: band.rect.midX + v.frame.minX, y: band.rect.midY + v.frame.minY))
        #expect(took, "pane A's thread band took no click")
        await drain { r.frame(); b.frame() }
        let inB = try #require(transcriptRow(demoB, text))
        let folded = LongTextFold.isFolded(idB, LongTextStore.shared.layout(text, width: inB.width, message: idB, markdown: false))
        #expect(!folded, "pane A's thread band left the message folded")
        #expect(abs(inB.height - expectedHeight(inB, scale: demoB.renderScale)) < 0.5,
                "pane B's row kept \(inB.height) pt after pane A's thread band expanded the message")
    }

    /// The y of the top of a pane's transcript viewport in the long message's text (from the text's top), as the
    /// transcript's anchor reads it (`applyLongTextHeights`).
    private func textYAtTop(_ demo: MessagesWindowView, _ key: String) throws -> CGFloat {
        let i = try #require(demo.model.index[key])
        return demo.collection.contentOffset.y + demo.rowsTopInset - MessagesWindowView.cvTop - demo.layout.contentTop(i) - Fixture.bubblePadY
    }

    /// Pane B is scrolled up into the folded message's tail when pane A expands it: the line at the top of pane B
    /// stays there (pane B's viewport keeps its text, as the pane that took the click does).
    @Test func anotherPaneKeepsTheLineAtItsTopWhenTheFoldChanges() async throws {
        let (r, text) = try await rig()
        defer { r.stop() }
        let b = Pane(r, height: 420)
        defer { b.stop() }
        await drain { r.frame(); b.frame() }
        let demoA = try #require(r.view.controller.demo), demoB = try #require(b.view.controller.demo)
        let idA = try messageID(demoA, text)
        defer { LongTextFold.collapse(idA) }
        let row = try #require(transcriptRow(demoB, text))
        let i = try #require(demoB.model.index[row.key])
        let lh = Fixture.lineHeight, line = 5
        let folded = CGFloat(LongTextFold.headLines) * lh + LongTextFold.bandHeight + CGFloat(line) * lh // tail line 5
        demoB.setOffset(demoB.layout.contentTop(i) + Fixture.bubblePadY + folded - demoB.rowsTopInset + MessagesWindowView.cvTop)
        demoB.userScrolled()
        b.frame()
        try #require(abs(try textYAtTop(demoB, row.key) - folded) < 1, "pane B could not scroll to the folded tail")
        let took = demoA.longTextBandHit(try transcriptBand(demoA, text))
        #expect(took, "pane A's band took no click")
        await drain { r.frame(); b.frame() }
        let total = LongTextStore.shared.layout(text, width: row.width, message: try messageID(demoB, text), markdown: false).totalLines
        let expanded = CGFloat(LongTextFold.tailFirst(total) + line) * lh
        let top = try textYAtTop(demoB, row.key)
        print("HomeLongTextFoldPanesTests: pane B's top after pane A's expand: text y \(top), its line at \(expanded)")
        #expect(abs(top - expanded) < 1, "pane B's top moved to text y \(top); its line is at \(expanded) in the expanded text")
    }

    /// Pane B is not shown (a tab behind another) when pane A expands the message: pane B lays out nothing then, and
    /// its row takes the expanded height when it shows.
    @Test func aHiddenPaneFollowsAFoldWhenShown() async throws {
        let (r, text) = try await rig()
        defer { r.stop() }
        let b = Pane(r)
        defer { b.stop() }
        await drain { r.frame(); b.frame() }
        let demoA = try #require(r.view.controller.demo), demoB = try #require(b.view.controller.demo)
        let idA = try messageID(demoA, text)
        defer { LongTextFold.collapse(idA) }
        let before = try #require(transcriptRow(demoB, text)).height
        b.view.isHidden = true
        let took = demoA.longTextBandHit(try transcriptBand(demoA, text))
        #expect(took, "pane A's band took no click")
        await drain { r.frame() }
        let whileHidden = try #require(transcriptRow(demoB, text)).height
        b.view.isHidden = false
        await drain { r.frame(); b.frame() }
        let inB = try #require(transcriptRow(demoB, text))
        print("HomeLongTextFoldPanesTests: pane B's row hidden: \(before) to \(whileHidden) pt; shown: \(inB.height) pt")
        #expect(whileHidden == before, "the hidden pane laid its row out (\(before) to \(whileHidden) pt)")
        #expect(abs(inB.height - expectedHeight(inB, scale: demoB.renderScale)) < 0.5, "pane B's row kept \(inB.height) pt when shown")
    }

    // MARK: A pane not shown

    /// A pane that is not shown (its view hidden, as a tab behind another) with the long message's thread open: the
    /// long-text publishes that land meanwhile derive no thread rows; showing the pane derives them once.
    /// Measured: thread row passes during 5 publishes while hidden, then on the show.
    @Test func aHiddenPaneDerivesItsThreadRowsWhenShown() async throws {
        let pin = MessagesLabHomeView.reduceMotionOverride
        MessagesLabHomeView.reduceMotionOverride = true // no open flight: a landing is not deferred for it
        defer { MessagesLabHomeView.reduceMotionOverride = pin }
        let (r, text) = try await rig()
        defer { r.stop() }
        let demo = try openThread(r.view, frames: { r.frame() }, text: text)
        await drain { r.frame() }
        let copy = try #require(threadRow(demo, text))
        guard case let .part(p) = copy.kind, case let .text(t, _) = p.part else { Issue.record("the thread copy is not a text row"); return }
        let layout = LongTextStore.shared.layout(t, width: copy.width, message: try messageID(demo, text), markdown: p.markdownFormat)
        r.view.isHidden = true
        let before = demo.threadRowPasses
        for _ in 0..<5 {
            LongTextCenter.schedule(layout)
            for _ in 0..<4 { await Task.yield() }
        }
        let hidden = demo.threadRowPasses - before
        r.view.isHidden = false
        for _ in 0..<4 { await Task.yield() }
        let shown = demo.threadRowPasses - before - hidden
        print("HomeLongTextFoldPanesTests: thread row passes while hidden over 5 publishes: \(hidden); on the show: \(shown)")
        #expect(hidden == 0, "the hidden pane derived its thread rows \(hidden) times for 5 publishes")
        #expect(shown == 1, "showing the pane derived its thread rows \(shown) times (once expected)")
    }
}
