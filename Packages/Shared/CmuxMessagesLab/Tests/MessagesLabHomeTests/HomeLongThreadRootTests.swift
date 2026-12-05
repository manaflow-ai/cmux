import AppKit
@testable import CmuxHomeCore
import Foundation
import ImageIO
import Testing
@testable import MessagesLabHome

/// CMUX-2276 (Lawrence 2026-12-05, a screen recording of the Chief chat): a 265-line message of mine, folded
/// ("Show all 265 lines"), with two Chief replies. A click on its "2 Replies" opened the thread view with the
/// root drawn as a tall blue bubble and no text in it. The transcript draws a long text as tiles
/// (TiledBubble.swift); the thread view draws each row once into its own canvas (`RowDraw.drawStatic`), and that
/// path drew a long text's balloon only. The real view over a real `HomeStore` (`HomeChatRig`); the thread opens
/// through the pane's click on "N Replies" (`ChatController.clicked`), as in the recording.
@MainActor @Suite(.serialized) struct HomeLongThreadRootTests {
    static let lines = 265

    /// `salt` goes on the first line: a text whose first 512 bytes differ is indexed anew (LongTextStore matches a text
    /// it indexed before by its bytes, and a text with the same start as a stream that grew).
    static func longText(salt: String = "") -> String {
        (1...lines).map { "\(HomeChatRig.tag) \($0 == 1 ? salt : "")Speaker \($0 % 2 + 1): line \($0) of the meeting notes Hgjpqy" }.joined(separator: "\n")
    }

    /// My long message with two Chief replies in its thread, then (`more`) a short message of mine with three.
    /// Returns the rig and the long message's id in the view (MessagesLab's row id, not the store's).
    private func rig(more: Bool = false, salt: String = "") async throws -> (HomeChatRig, ID) {
        let r = try await HomeChatRig(history: 6)
        let text = Self.longText(salt: salt)
        await r.send(text)
        await HomeChatRig.until { [store = r.store] in
            store.transcript(for: HomeChatRig.conversation).contains { $0.plainText == text && $0.messageID != nil }
        }
        let root = try #require(r.store.transcript(for: HomeChatRig.conversation).first { $0.plainText == text }?.messageID)
        for n in 1...2 {
            #expect(await r.post([.text("\(HomeChatRig.tag) Chief reply \(n) to the notes")], key: IdempotencyKey("long-root-reply-\(n)"), threadRoot: root))
        }
        if more {
            let ask = "\(HomeChatRig.tag) make one PR with everything and tell me what to verify"
            await r.send(ask)
            await HomeChatRig.until { [store = r.store] in
                store.transcript(for: HomeChatRig.conversation).contains { $0.plainText == ask && $0.messageID != nil }
            }
            let second = try #require(r.store.transcript(for: HomeChatRig.conversation).first { $0.plainText == ask }?.messageID)
            for n in 1...3 {
                let words = "\(HomeChatRig.tag) Starting a new agent on it, part \(n): it merges every open PR from your prompts into one draft PR, makes one dev build, and writes a single checklist of what to verify."
                #expect(await r.post([.text(words)], key: IdempotencyKey("long-root-more-\(n)"), threadRoot: second))
            }
        }
        for _ in 0..<4 { r.frame() }
        let lab = try #require(r.view.controller.store?.state.conversation.messages.first {
            $0.parts.contains { if case let .text(t, _) = $0 { t == text } else { false } }
        }, "the view has no row for the long message")
        return (r, lab.id)
    }

    /// Opens the long root's thread with a click on its "N Replies" words.
    private func openThread(_ r: HomeChatRig, root: ID) throws -> MessagesWindowView {
        let demo = try #require(r.view.controller.demo)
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
        let p = try #require(spot, "the long message shows no \"N Replies\" to click")
        r.view.controller.clicked(p)
        for _ in 0..<4 { r.frame() }
        try #require(r.view.debugOpenThread == root, "a click on \"2 Replies\" did not open the long message's thread")
        try #require(demo.threadOpen && !demo.threadViews.isEmpty)
        return demo
    }

    /// The long text's blocks measured off main land (`LongTextLayout.measureQueue`), and their publishes run on main
    /// (`LongTextCenter`: the thread view's copies are drawn again).
    private func drain(_ r: HomeChatRig) async {
        LongTextLayout.measureQueue.waitUntilAllOperationsAreFinished()
        for _ in 0..<4 { await Task.yield(); r.frame() }
    }

    /// The thread view's copy of the root: its canvas and row.
    private func rootCopy(_ demo: MessagesWindowView, root: ID) throws -> (CanvasView, RowSpec) {
        let pair = zip(demo.threadViews, demo.threadSpecs).first { _, spec in
            if case let .part(p) = spec.kind, p.ref.messageId == root { true } else { false }
        }
        let (v, spec) = try #require(pair, "the thread view has no row for the root")
        try #require(TiledBubble.applies(spec), "the root is a long text row (else this test checks nothing)")
        return (v, spec)
    }

    /// The canvas as drawn, at 2x, and its light pixels (my text is white on the blue balloon) per row of points.
    /// `redraw`: draw the canvas now; false: only if it is marked for drawing, as the display cycle does (a canvas
    /// nothing marked keeps the pixels it drew last).
    private func lightRows(_ v: CanvasView, redraw: Bool = true) throws -> [Int] {
        let scale: CGFloat = 2, size = v.frame.size
        let w = Int(size.width * scale), h = Int(size.height * scale)
        let ctx = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)
        if redraw { v.layer.setNeedsDisplay() }
        v.layer.displayIfNeeded()
        v.layer.render(in: ctx)
        let data = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
        var rows = [Int](repeating: 0, count: Int(size.height.rounded(.up)))
        // Memory row 0 is the top of the canvas (the context's y-down flip above).
        for y in 0..<h {
            var n = 0
            for x in 0..<w {
                let p = data + (y * w + x) * 4
                if p[0] > 215, p[1] > 215, p[2] > 215, p[3] > 200 { n += 1 }
            }
            let pt = y / Int(scale)
            if rows.indices.contains(pt) { rows[pt] += n }
        }
        return rows
    }

    /// The light pixels between two y values of the canvas (points).
    private func light(_ rows: [Int], _ a: CGFloat, _ b: CGFloat) -> Int {
        let lo = max(0, Int(a)), hi = min(rows.count, Int(b.rounded(.up)))
        return lo < hi ? rows[lo..<hi].reduce(0, +) : 0
    }

    @Test func aFoldedLongRootShowsItsTextInTheThreadView() async throws {
        let (r, root) = try await rig()
        defer { r.stop() }
        let demo = try openThread(r, root: root)
        await drain(r)
        let (v, spec) = try rootCopy(demo, root: root)
        try #require(LongTextFold.isFolded(root, layoutOf(spec)), "a 265-line message is folded in the thread view as in the transcript")
        let rows = try lightRows(v)
        let body = RowDraw.bodyRect(spec)
        let lh = Fixture.lineHeight, textTop = body.minY + Fixture.bubblePadY
        let headEnd = textTop + CGFloat(LongTextFold.headLines) * lh
        let bandEnd = headEnd + LongTextFold.bandHeight
        // Every line of the head and the tail draws text; the band draws its "Show all 265 lines".
        var blank: [String] = []
        for i in 0..<LongTextFold.headLines where light(rows, textTop + CGFloat(i) * lh, textTop + CGFloat(i + 1) * lh) < 40 {
            blank.append("head line \(i + 1)")
        }
        for i in 0..<LongTextFold.tailLines where light(rows, bandEnd + CGFloat(i) * lh, bandEnd + CGFloat(i + 1) * lh) < 40 {
            blank.append("tail line \(Self.lines - LongTextFold.tailLines + i + 1)")
        }
        #expect(blank.isEmpty, "the thread view's root bubble is blank at \(blank.count) of 80 lines: \(blank.prefix(6))")
        #expect(light(rows, headEnd, bandEnd) >= 40, "the thread view's root draws no \"Show all 265 lines\" band")
    }

    /// The expanded root is many screens tall: its copy draws every line the scroll can reach soon
    /// (`MessagesWindowView.threadReach`) and none far outside it (a draw on main stays bounded), at the open (the newest
    /// end) and after a scroll back to its first line, which marks the copy for drawing again (no timer).
    @Test func anExpandedLongRootShowsEveryLineInTheThreadView() async throws {
        let (r, root) = try await rig()
        defer { r.stop() }
        LongTextFold.expand(root)
        defer { LongTextFold.collapse(root) }
        let demo = try openThread(r, root: root)
        await drain(r)
        let lh = Fixture.lineHeight
        for step in ["at the open", "scrolled to the root's first line"] {
            let open = step == "at the open"
            if !open { #expect(demo.scrollThread(by: demo.threadScrollRange), "the thread view does not scroll") }
            // The display cycle draws the copy if it is marked (it asks for the blocks it lacks), then they land.
            try rootCopy(demo, root: root).0.layer.displayIfNeeded()
            await drain(r)
            let (v, spec) = try rootCopy(demo, root: root)
            let layout = layoutOf(spec)
            #expect(!LongTextFold.isFolded(root, layout))
            let reach = try #require(demo.threadReach(v), "the expanded root's copy is more than 4 spaces tall (else this test checks no bound)")
            let rows = try lightRows(v, redraw: open)
            let textTop = RowDraw.bodyRect(spec).minY + Fixture.bubblePadY
            let lines = (0..<layout.totalLines).map { (n: $0 + 1, top: textTop + CGFloat($0) * lh) }
            let reached = lines.filter { reach.contains($0.top) && reach.contains($0.top + lh) }
            let blank = reached.filter { light(rows, $0.top, $0.top + lh) < 40 }.map { $0.n }
            #expect(!reached.isEmpty && blank.isEmpty,
                    "\(step): the expanded root draws no text at \(blank.count) of the \(reached.count) lines the scroll reaches (first: \(blank.prefix(6)))")
            // The first draw: a tile draws whole (16 lines), and past a tile and its overflow from the reach no line draws.
            // (After the scroll only the reach is drawn again: the lines drawn at the open keep their pixels.)
            if open {
                let pad = CGFloat(TiledBubble.linesPerTile + 1) * lh + TiledBubble.overflow
                let far = lines.filter { $0.top > reach.upperBound + pad || $0.top + lh < reach.lowerBound - pad }
                let drawn = far.filter { light(rows, $0.top, $0.top + lh) >= 40 }.map { $0.n }
                #expect(!far.isEmpty && drawn.isEmpty, "\(step): the copy draws \(drawn.count) of the \(far.count) lines far out of the scroll's reach (first: \(drawn.prefix(6)))")
            } else {
                #expect(reached.first?.n == 1, "scrolled to the top, the reach starts at line \(reached.first?.n ?? 0)")
            }
        }
    }

    /// The thread view draws the root's "Show all 265 lines" band: a click on it expands the root there (and its
    /// transcript row: the fold is one per message), not a transcript row under the backdrop, and the view stays open.
    @Test func aClickOnTheThreadViewsBandExpandsTheRoot() async throws {
        let (r, root) = try await rig()
        defer { r.stop() }
        defer { LongTextFold.collapse(root) }
        let demo = try openThread(r, root: root)
        await drain(r)
        let (v, spec) = try rootCopy(demo, root: root)
        guard case let .part(row) = spec.kind else { return }
        let band = try #require(TiledBubble.wholeBand(spec, row: row, body: RowDraw.bodyRect(spec)), "the folded root's copy has a band")
        try #require(band.folded)
        let before = spec.height
        // The view opens at its newest row: the band (under the head, 40 lines down) is scrolled into its space first.
        demo.scrollThread(by: demo.threadArea.midY - (v.frame.minY + band.rect.midY))
        let at = CGPoint(x: band.rect.midX + v.frame.minX, y: band.rect.midY + v.frame.minY)
        try #require(demo.threadArea.contains(at), "the band is not in the thread view's space (\(at), \(demo.threadArea))")
        r.view.controller.clicked(at)
        for _ in 0..<4 { r.frame() }
        #expect(demo.threadOpen && r.view.debugOpenThread == root, "a click on the band closed the thread view")
        let (_, after) = try rootCopy(demo, root: root)
        #expect(!LongTextFold.isFolded(root, layoutOf(after)), "a click on the thread view's band left the root folded")
        #expect(after.height > before + 100, "the root's copy did not grow (\(before) to \(after.height))")
        // The 41st line takes the band's place (the head stays), as the transcript's band does.
        let (v2, _) = try rootCopy(demo, root: root)
        let line41 = v2.frame.minY + RowDraw.bodyRect(after).minY + Fixture.bubblePadY + CGFloat(LongTextFold.headLines) * Fixture.lineHeight
        #expect(abs(line41 - (v.frame.minY + band.rect.minY)) < 1, "line 41 is at \(line41), the band was at \(v.frame.minY + band.rect.minY)")
    }

    /// The fold is one per message: expanded elsewhere (another pane's band) while this view's rows keep the folded size,
    /// the copy draws the fold its balloon was sized for (head, band, tail), not 265 lines cut off at its bottom.
    @Test func aFoldChangedElsewhereKeepsTheCopysFold() async throws {
        let (r, root) = try await rig()
        defer { r.stop() }
        defer { LongTextFold.collapse(root) }
        let demo = try openThread(r, root: root)
        await drain(r)
        LongTextFold.expand(root) // no rebuild in this view
        let (v, spec) = try rootCopy(demo, root: root)
        let rows = try lightRows(v)
        let body = RowDraw.bodyRect(spec)
        let lh = Fixture.lineHeight, textTop = body.minY + Fixture.bubblePadY
        let headEnd = textTop + CGFloat(LongTextFold.headLines) * lh
        let bandEnd = headEnd + LongTextFold.bandHeight
        #expect(light(rows, headEnd, bandEnd) >= 40, "the copy sized folded draws no band after a fold change elsewhere")
        #expect(light(rows, bandEnd, bandEnd + lh) >= 40, "the copy sized folded draws no tail after a fold change elsewhere")
    }

    /// The second half of the recording: under the long thread, a short message of mine and three Chief replies
    /// arrive while the transcript sits at its newest row. The newest bubble ends above the message box.
    @Test func theNewestReplyEndsAboveTheMessageBox() async throws {
        let (r, _) = try await rig(more: true)
        defer { r.stop() }
        let demo = try #require(r.view.controller.demo)
        for _ in 0..<4 { r.frame() }
        var newest: (CGFloat, String)?
        for case let cell as RowCell in demo.collection.visibleCells where !cell.isHidden {
            guard let spec = cell.spec, case let .part(p) = spec.kind else { continue }
            let b = cell.convert(RowDraw.bodyRect(spec), to: demo)
            if newest.map({ b.maxY > $0.0 }) ?? true { newest = (b.maxY, p.ref.messageId) }
        }
        let (bottom, id) = try #require(newest)
        #expect(bottom <= demo.fieldTop + 0.5, "the newest bubble (\(id)) ends at \(bottom), under the message box (top \(demo.fieldTop))")
    }

    /// The thread opened while the root's scan was still running (its scan held on its own queue,
    /// `LongTextStore.scanOffMain`: a text whose scan has not landed has a placeholder index): its copy drew no text, as
    /// the placeholder has none. When the scan lands (`LongTextCenter.publish`), the copy draws the root's first and last
    /// lines and its band: it is marked and drawn again on that event, with no timer. The copy is drawn at the open (as
    /// the display cycle draws it) and read after the landing only as the display cycle would draw it again.
    @Test func aRootWhoseScanLandsAfterTheOpenDrawsItsTextThen() async throws {
        let held = DispatchQueue(label: "cmux2276.scan-held")
        held.suspend()
        let salt = "scan held \(UUID().uuidString) "
        let store = LongTextStore.shared
        store.scanOffMain = { $0.contains(salt) ? held : nil }
        var released = false
        defer {
            store.scanOffMain = { _ in nil }
            if !released { held.resume() }
        }
        let (r, root) = try await rig(salt: salt)
        defer { r.stop() }
        let demo = try openThread(r, root: root)
        // The engine's wakes (the rig's scheduler runs none): a landing during the open's flight asks for one.
        var wakes: [Double] = []
        demo.requestWake = { wakes.append($0) }
        let (v0, spec0) = try rootCopy(demo, root: root)
        try #require(!layoutOf(spec0).index.ready, "the scan is held, so the root is still a placeholder at the open")
        let atOpen = try lightRows(v0)
        let body0 = RowDraw.bodyRect(spec0)
        #expect(light(atOpen, body0.minY + Fixture.bubblePadY, body0.maxY - Fixture.bubblePadY) < 40, "a placeholder draws no text")
        held.resume()
        released = true
        await HomeChatRig.until { [spec0] in
            guard case let .part(p) = spec0.kind, case let .text(t, _) = p.part else { return true }
            return LongTextStore.shared.layout(t, width: spec0.width, message: p.ref.messageId, markdown: p.markdownFormat).index.ready
        }
        for _ in 0..<4 { r.frame() }
        await drain(r)
        // On the landing the copy drew again: its first line shows text (in place while the view flies open, at the
        // placeholder's height; its rows are derived again when the flight ends, at the wake it asked for: `settle(at:)`
        // runs at that engine time, whatever the clock reads).
        let (v1, spec1) = try rootCopy(demo, root: root)
        let top1 = RowDraw.bodyRect(spec1).minY + Fixture.bubblePadY
        #expect(light(try lightRows(v1, redraw: false), top1, top1 + Fixture.lineHeight) >= 40, "after the scan landed, the root's first line is blank")
        if let wake = wakes.max() { demo.settle(at: wake) }
        try expectFoldedText(demo, root: root, wakes.isEmpty ? "after the scan landed" : "after the open's flight")
    }

    /// The root's folded copy, read only as the display cycle draws it (a copy nothing marked keeps its pixels): its
    /// head and tail lines draw text, and its band draws.
    private func expectFoldedText(_ demo: MessagesWindowView, root: ID, _ step: String) throws {
        let (v, spec) = try rootCopy(demo, root: root)
        let layout = layoutOf(spec)
        try #require(layout.index.ready, "\(step): the scan landed")
        try #require(LongTextFold.isFolded(root, layout))
        let rows = try lightRows(v, redraw: false)
        let body = RowDraw.bodyRect(spec)
        let lh = Fixture.lineHeight, textTop = body.minY + Fixture.bubblePadY
        let headEnd = textTop + CGFloat(LongTextFold.headLines) * lh
        let bandEnd = headEnd + LongTextFold.bandHeight
        var blank: [String] = []
        for i in 0..<LongTextFold.headLines where light(rows, textTop + CGFloat(i) * lh, textTop + CGFloat(i + 1) * lh) < 40 {
            blank.append("head line \(i + 1)")
        }
        for i in 0..<LongTextFold.tailLines where light(rows, bandEnd + CGFloat(i) * lh, bandEnd + CGFloat(i + 1) * lh) < 40 {
            blank.append("tail line \(Self.lines - LongTextFold.tailLines + i + 1)")
        }
        #expect(blank.isEmpty, "\(step): the thread view's root is blank at \(blank.count) of 80 lines: \(blank.prefix(6))")
        #expect(light(rows, headEnd, bandEnd) >= 40, "\(step): the thread view's root draws no \"Show all\" band")
    }

    /// The clip's first and last frames: under "3 Replies", a Chief bubble ("Starting a new agent on it...") ran
    /// under the message box. That bubble is a thread reply (its `reply_to` the short message), shown inline under its
    /// root as Messages does; the chat held newer messages below it, so the transcript was scrolled up
    /// and the rows under the box were the rest of the transcript. The Chief's turn streamed that reply in the
    /// transcript and posted it in the thread under the turn's key: at the newest row it shows once, inline, and ends
    /// above the message box.
    @Test func aStreamedThreadReplyAtTheNewestEndsAboveTheMessageBox() async throws {
        let r = try await HomeChatRig(history: 6)
        defer { r.stop() }
        let ask = "\(HomeChatRig.tag) make one PR with everything and tell me what to verify"
        await r.send(ask)
        await HomeChatRig.until { [store = r.store] in
            store.transcript(for: HomeChatRig.conversation).contains { $0.plainText == ask && $0.messageID != nil }
        }
        let root = try #require(r.store.transcript(for: HomeChatRig.conversation).first { $0.plainText == ask }?.messageID)
        for _ in 0..<4 { r.frame() }
        let words = "\(HomeChatRig.tag) Starting a new agent on it: it merges every open PR from your prompts into one draft PR."
        let turn = IdempotencyKey("turn:long-root-stream:1")
        r.delta(turn.rawValue, seq: 0, words)
        for _ in 0..<4 { r.frame() }
        #expect(r.bubbles().contains(words), "the turn streams in the transcript")
        #expect(await r.post([.text(words)], key: turn, threadRoot: root))
        for _ in 0..<8 { r.frame() }
        let demo = try #require(r.view.controller.demo)
        #expect(!demo.threadOpen)
        #expect(r.view.controller.store?.state.ui.streams.isEmpty == true, "the turn's stream ended")
        #expect(r.view.controller.store?.state.conversation.messages.last?.replyTo != nil, "the posted reply is a thread reply")
        var shown: [CGFloat] = [], under: [String] = []
        for case let cell as RowCell in demo.collection.visibleCells where !cell.isHidden && cell.contentView.layer.opacity > Animate.hiddenOpacity {
            guard let spec = cell.spec, case let .part(p) = spec.kind else { continue }
            let body = cell.convert(RowDraw.bodyRect(spec), to: demo)
            if case let .text(t, _) = p.part, t == words { shown.append(body.maxY) }
            if body.maxY > demo.fieldTop + 0.5 { under.append("\(spec.key) ends at y \(body.maxY)") }
        }
        #expect(shown.count == 1, "the reply shows \(shown.count) times in the transcript (inline once)")
        #expect(under.isEmpty, "rows end under the message box (top \(demo.fieldTop)): \(under)")
    }

    /// The window server composites the GUI host's window (`CMUX_WINDOW_CAPTURE` set on a Mac with a
    /// logged-in screen); elsewhere no picture shows what a person sees with a thread open.
    static let windowCapture = ProcessInfo.processInfo.environment["CMUX_WINDOW_CAPTURE"] != nil

    /// The pane, the transcript and then the open thread, into `.build/long-thread-root-shots/` (the before and after
    /// pictures of CMUX-2276: the GUI-host step returns them with its artifacts). Taken from the window server, as a
    /// person sees them: `CALayer.render(in:)` draws no `CABackdropLayer`, so an offscreen picture of an open thread
    /// showed the transcript unblurred under it (its own "Delivered" 4 pt above the copy's: two labels).
    @Test(.enabled(if: windowCapture, "set CMUX_WINDOW_CAPTURE on a GUI host to write the shots"))
    func theTranscriptAndTheOpenThreadRenderToTheShots() async throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let out = package.appendingPathComponent(".build/long-thread-root-shots", isDirectory: true)
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let (r, root, restore) = try await onScreenRig()
        defer { r.stop(); restore() }
        try await settle(r)
        try write(try #require(Self.windowServerImage(r.window), "the window server gave no image of the test window"),
                  to: out.appendingPathComponent("1-transcript.png"))
        _ = try openThread(r, root: root)
        try await settle(r)
        try write(try #require(Self.windowServerImage(r.window)), to: out.appendingPathComponent("2-thread.png"))
    }

    /// The doubled "Delivered" under the thread root (the PR's first shots, 2026-12-05): the thread view draws the root's
    /// receipt once, and the transcript's own receipt sits under the backdrop, blurred away on screen (as in Lawrence's
    /// clip: one "Read 2:13 AM"). The second label was the offscreen picture's: `CALayer.render(in:)` draws no
    /// `CABackdropLayer` blur. On screen one label shows; offscreen two do (the check sees a doubled label).
    @Test(.enabled(if: windowCapture, "set CMUX_WINDOW_CAPTURE on a GUI host"))
    func theOpenThreadShowsTheRootsReceiptOnce() async throws {
        let (r, root, restore) = try await onScreenRig()
        defer { r.stop(); restore() }
        let demo = try openThread(r, root: root)
        try await settle(r)
        let (v, spec) = try rootCopy(demo, root: root)
        let body = RowDraw.bodyRect(spec).offsetBy(dx: v.frame.minX, dy: v.frame.minY)
        // Under the root, right of its middle (the receipts; the tail's blue and the replies on the left are not grey ink),
        // in window points, y up. The view's own `convert(_:to: nil)` gives its root view's points, y down: through the
        // window's content layer instead.
        let content = try #require(r.window.contentView?.layer)
        var band = demo.layer.convert(CGRect(x: body.midX, y: body.maxY, width: demo.bounds.width - body.midX, height: 30), to: content)
        if content.contentsAreFlipped() { band.origin.y = content.bounds.height - band.maxY }
        let screen = try #require(Self.windowServerImage(r.window), "the window server gave no image of the test window")
        let onScreen = try receiptInk(screen, band: band, imageTop: r.window.frame.height, scale: r.window.backingScaleFactor)
        let picture = try render(r.view)
        let offscreen = try receiptInk(picture, band: band, imageTop: r.view.bounds.height, scale: 2)
        // Both pictures beside the shots (the GUI-host step returns them): what each check read.
        let out = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/long-thread-root-shots", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try write(screen, to: out.appendingPathComponent("3-receipt-on-screen.png"))
        try write(picture, to: out.appendingPathComponent("4-receipt-offscreen.png"))
        #expect((5...10).contains(onScreen.rows), "on screen the receipt under the thread root covers \(onScreen.rows) pt rows (one label: about 9)")
        // Offscreen the transcript's receipt shows under the copy's, a few points above it (dimmer, through the tint): the
        // two overlap, so the check counts their ink (one label's pixels on screen; about half as many again offscreen).
        #expect(offscreen.pixels * 4 >= onScreen.pixels * 5,
                "offscreen the check sees no second receipt: \(offscreen.pixels) grey pixels (\(offscreen.rows) pt rows), on screen \(onScreen.pixels) (\(onScreen.rows))")
    }

    /// The rig in a window on screen, Reduce Motion pinned (the backdrop blurs at once); `restore` undoes both.
    private func onScreenRig() async throws -> (HomeChatRig, ID, () -> Void) {
        let pin = MessagesLabHomeView.reduceMotionOverride
        MessagesLabHomeView.reduceMotionOverride = true
        RowCell.synchronousBitmaps = true
        let (r, root) = try await rig(more: false)
        r.window.orderFrontRegardless()
        return (r, root, {
            r.window.orderOut(nil)
            RowCell.synchronousBitmaps = false
            MessagesLabHomeView.reduceMotionOverride = pin
        })
    }

    /// This process's window as the window server composites it (`CGWindowListCreateImage`, looked up at run time: the
    /// SDK marks it unavailable to Swift; an app's own window needs no Screen Recording grant; the same call as
    /// CmuxNextDesign's `NSWindow.windowServerImage(of:)`). Nil off a GUI session.
    static func windowServerImage(_ window: NSWindow) -> CGImage? {
        typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard window.windowNumber > 0, let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        let create = unsafeBitCast(symbol, to: CreateImage.self)
        // kCGWindowListOptionIncludingWindow; kCGWindowImageBoundsIgnoreFraming | kCGWindowImageBestResolution.
        return create(.null, 1 << 3, UInt32(window.windowNumber), (1 << 0) | (1 << 3))?.takeRetainedValue()
    }

    /// The point rows of `band` (window coordinates, y up) with light grey text pixels in `image`, whose top edge is
    /// window y `imageTop` at `scale`: one "Delivered" covers about 8 (the first shots: grey 154 on 18); two 4 pt apart
    /// about 12 (the one under the tint, grey 65 to 91). Blurred under the backdrop (9.5 pt) it stays under the threshold.
    /// The grey (receipt) ink in `band`: the point rows holding some, and its pixels per point (device pixels / scale²).
    private func receiptInk(_ image: CGImage, band: CGRect, imageTop: CGFloat, scale: CGFloat) throws -> (rows: Int, pixels: Int) {
        let w = image.width, h = image.height
        let ctx = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let data = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
        var rows = 0, pixels = 0
        for pt in 0..<Int(band.height) {
            let y0 = Int(((imageTop - band.maxY) + CGFloat(pt)) * scale)
            var n = 0
            for y in y0..<min(h, y0 + Int(scale)) where y >= 0 {
                for x in max(0, Int(band.minX * scale))..<min(w, Int(band.maxX * scale)) {
                    let p = data + (y * w + x) * 4
                    let r = Int(p[0]), g = Int(p[1]), b = Int(p[2])
                    if (r + g + b) / 3 > 45, abs(r - g) < 24, abs(g - b) < 30 { n += 1 }
                }
            }
            if n >= 4 { rows += 1 }
            pixels += n
        }
        return (rows, Int(CGFloat(pixels) / (scale * scale)))
    }

    /// Before a window-server capture: the in-process work lands (the measure and tile queues, then their completions on
    /// main), then the window server composites the committed layers.
    private func settle(_ r: HomeChatRig) async throws {
        await drain(r)
        for _ in 0..<4 {
            TiledBubble.tileQueue.waitUntilAllOperationsAreFinished()
            for _ in 0..<4 { await Task.yield(); r.frame() }
            await drain(r)
        }
        for _ in 0..<6 {
            r.frame()
            // Justification: the window server composites the window out of process and gives a test no completion
            // event; a bounded wait lets it show the last commit (window-server shots only; without it the capture
            // raced the backdrop's blur on the GUI host).
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func render(_ view: NSView) throws -> CGImage {
        let layer = try #require(view.layer)
        let scale: CGFloat = 2, size = view.bounds.size
        let ctx = try #require(CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(Fixture.background.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)
        view.displayIfNeeded()
        layer.render(in: ctx)
        return try #require(ctx.makeImage())
    }

    private func write(_ image: CGImage, to url: URL) throws {
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
    }

    private func layoutOf(_ spec: RowSpec) -> LongTextLayout {
        guard case let .part(p) = spec.kind, case let .text(t, _) = p.part else { preconditionFailure("not a text row") }
        return LongTextStore.shared.layout(t, width: spec.width, message: p.ref.messageId, markdown: p.markdownFormat)
    }
}
