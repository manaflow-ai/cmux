import CmuxMetalTranscriptCore
import CoreText
import CryptoKit
import Foundation
import Testing

@Suite("Metal transcript")
struct MetalTranscriptTests {
    /// The Swift fixtures are the Python script's, byte for byte (old views load the script's output, the Metal
    /// view builds them in process: both must draw the same transcript).
    @Test func fixturesMatchThePythonGenerator() throws {
        let url = try #require(Bundle.module.url(forResource: "expected-sha256", withExtension: "json"))
        let expected = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
        for (key, sha) in expected.sorted(by: { $0.key < $1.key }) {
            let parts = key.split(separator: "@")
            let size = parts.count > 1 ? Int(parts[1]) : nil
            let set = try #require(TranscriptFixtures.Set(name: String(parts[0]), size: size))
            let bytes = TranscriptFixtures.jsonLines(TranscriptFixtures.items(set))
            let digest = SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
            #expect(digest == sha, "\(key)")
        }
    }

    @Test func heightIndexAgreesWithALinearScan() {
        var heights: [Double] = []
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<1000 { heights.append(Double(Int.random(in: 0...80, using: &rng))) }
        var index = HeightIndex(heights: heights)
        var appended = HeightIndex()
        for h in heights { appended.append(h) }
        for _ in 0..<200 {
            let i = Int.random(in: 0..<heights.count, using: &rng)
            let h = Double(Int.random(in: 1...120, using: &rng))
            heights[i] = h
            index.set(i, h)
            appended.set(i, h)
        }
        var top = 0.0
        for i in heights.indices {
            #expect(index.top(i) == top)
            #expect(appended.top(i) == top)
            if heights[i] > 0 {
                let probe = top + heights[i] / 2
                #expect(index.block(at: probe).index == i)
            }
            top += heights[i]
        }
        #expect(index.total == top)
        index.removeLast(10)
        #expect(index.total == heights.dropLast(10).reduce(0, +))
    }

    /// Streaming an answer in small chunks leaves the same blocks as scanning the whole answer at once.
    @Test func streamedTailMatchesAFullScan() {
        let answer = TranscriptFixtures.items(.stream(bytes: 60_000))[0].text
        let full = TranscriptDocument(metrics: .mac)
        full.setItems([TranscriptItem(id: "a", role: .assistant, kind: .text, text: answer)])

        let streamed = TranscriptDocument(metrics: .mac)
        streamed.setItems([TranscriptItem(id: "a", role: .assistant, kind: .text, text: [])])
        var cursor = 0
        var step = 1
        while cursor < answer.count {
            let end = min(answer.count, cursor + step)
            streamed.appendText(Array(answer[cursor..<end]))
            cursor = end
            step = step % 97 + 7
        }
        #expect(streamed.blockCount == full.blockCount)
        for i in 0..<min(streamed.blockCount, full.blockCount) {
            let a = streamed.blocks[i], b = full.blocks[i]
            #expect(a.kind == b.kind && a.start == b.start && a.end == b.end && a.flags == b.flags && a.meta == b.meta,
                    "block \(i)")
        }
    }

    /// A reader scrolled up keeps their place while blocks above them are laid out (estimates turn exact).
    /// On the main actor: the document is owned by the main thread, where background layout lands.
    @MainActor @Test func readerKeepsTheirPlaceWhileBlocksAboveLayOut() {
        let document = TranscriptDocument(metrics: .mac, width: 700)
        document.setItems(TranscriptFixtures.items(.mixed(count: 400)))
        let viewport = TranscriptViewport(document: document)
        viewport.setHeight(800)
        viewport.setOffset(document.totalHeight / 2, byReader: true)
        _ = viewport.frame()
        let anchor = viewport.anchorBlock
        let screenY = document.top(of: anchor) - viewport.offset
        // Lay out everything above, as the background would.
        for i in stride(from: anchor - 1, through: 0, by: -1) {
            let (_, delta) = document.laidBlock(i)
            viewport.applyHeightChange(block: i, delta: delta, anchor: anchor)
        }
        #expect(abs((document.top(of: anchor) - viewport.offset) - screenY) < 0.5)
    }

    /// The same through the real background path: the prefetch around the viewport lands its exact heights above
    /// the reader, and the text on screen stays put (the review of cfda91f: the anchor was read after the landed
    /// heights were written, so a block above could count as below and the text moved).
    @MainActor @Test func readerKeepsTheirPlaceWhenBackgroundLayoutLands() async {
        let document = TranscriptDocument(metrics: .mac, width: 700)
        document.setItems(TranscriptFixtures.items(.mixed(count: 400)))
        let viewport = TranscriptViewport(document: document)
        viewport.setHeight(800)
        viewport.setOffset(document.totalHeight / 2, byReader: true)
        _ = viewport.frame()
        let anchor = viewport.anchorBlock
        let screenY = document.top(of: anchor) - viewport.offset
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            var resumed = false
            viewport.onBackgroundLayout = {
                guard !resumed else { return }
                resumed = true
                done.resume()
            }
        }
        #expect(document.stats.backgroundLayouts > 0)
        #expect(abs((document.top(of: anchor) - viewport.offset) - screenY) < 0.5)
    }

    /// A rebuild that pages history in above and drops the newest row (the working line at a turn's end) keeps a
    /// reader scrolled up on the text they were reading, not following the bottom; a reader at the bottom stays there.
    @MainActor @Test func readerKeepsTheirItemAcrossARebuild() throws {
        let items = TranscriptFixtures.items(.mixed(count: 200))
        let document = TranscriptDocument(metrics: .mac, width: 700)
        document.setItems(items)
        let viewport = TranscriptViewport(document: document)
        viewport.setHeight(800)
        viewport.setOffset(document.totalHeight / 2, byReader: true)
        _ = viewport.frame()
        let anchor = viewport.anchorBlock
        let topItem = Int(document.blocks[anchor].item)
        let id = document.items[topItem].id
        let intoItem = anchor - document.firstBlock(ofItem: topItem)
        let screenY = document.top(of: anchor) - viewport.offset
        let older = (0..<30).map { TranscriptItem(id: "older-\($0)", role: .assistant, kind: .text, string: "Paged in \($0).") }
        let reading = viewport.readingAnchor
        document.setItems(older + items.dropLast())
        viewport.restore(reading)
        _ = viewport.frame()
        let item = try #require(document.items.firstIndex { $0.id == id })
        let block = document.firstBlock(ofItem: item) + intoItem
        #expect(!viewport.followsBottom)
        #expect(abs((document.top(of: block) - viewport.offset) - screenY) < 0.5)

        // A row that goes up with what comes in under it does not hold the place: the one after it does.
        let next = document.items[item + 1].id
        let below = document.top(of: document.firstBlock(ofItem: item + 1)) - viewport.offset
        let passing = viewport.readingAnchor.passing { $0 == id }
        var filled = document.items
        filled.insert(contentsOf: older.map { TranscriptItem(id: "in-" + $0.id, role: .assistant, kind: .text, string: "Read later.") }, at: item + 1)
        document.setItems(filled)
        viewport.restore(passing)
        let after = try #require(document.items.firstIndex { $0.id == next })
        #expect(abs((document.top(of: document.firstBlock(ofItem: after)) - viewport.offset) - below) < 0.5)

        viewport.scrollToBottom()
        let following = viewport.readingAnchor
        document.setItems(items)
        viewport.restore(following)
        #expect(viewport.followsBottom && viewport.offset == viewport.maxOffset)
    }

    /// What a rebuild puts in over the item the reader is on can show above it, and stands on estimates until it is laid out: that
    /// moves it, and not the item. (The phone at 797ea3fc moved the first turn 24 px as the one before it came in.)
    @MainActor @Test func whatComesInOverTheReadersItemDoesNotMoveIt() throws {
        let document = TranscriptDocument(metrics: .mac, width: 700), viewport = TranscriptViewport(document: document)
        func text(_ id: String, _ words: String) -> TranscriptItem { TranscriptItem(id: id, role: .assistant, kind: .text, string: words) }
        let read = (0..<40).map { text("read-\($0)", "Bed \($0) is watered.") }
        document.setItems([text("waits", "Reading what came before.")] + read)
        viewport.setHeight(800)
        viewport.setOffset(10, byReader: true)
        _ = viewport.frame()
        func place() throws -> Double {
            let item = try #require(document.items.firstIndex { $0.id == "read-0" })
            return document.top(of: document.firstBlock(ofItem: item)) - viewport.offset
        }
        let before = try place(), reading = viewport.readingAnchor.passing { $0 == "waits" }
        try #require(before > 5, "it is not the row at the view's top")
        // Lines wider than an estimate takes them for: each is laid out taller than it was.
        document.setItems((0..<4).map { text("older-\($0)", String(repeating: "WWWWWW MMMMMM ", count: 24)) } + read)
        let estimated = document.totalHeight
        viewport.restore(reading)
        for _ in 0..<3 { _ = viewport.frame() }
        #expect(document.totalHeight != estimated)
        let after = try place()
        #expect(abs(after - before) < 0.01, "from \(before) to \(after)")
        // Once the reader moves, what is at the view's top holds again.
        viewport.setOffset(viewport.offset - 60, byReader: true)
        #expect(viewport.standingBlock == viewport.anchorBlock)
    }

    /// The host holds a long chat around its reader: they scroll down to the last item it has, the rest comes under it, and
    /// they stay where they were. One who asks for the end goes on to it, and the chat's own end is followed.
    /// The phone's keyboard comes up under a reader in the middle of a chat: the line over the composer stays over it, and the
    /// top of the view is covered. Metal kept the top line, so the keyboard hid the lines being read.
    @MainActor @Test func theKeyboardCoversTheTopOfAPhonesChatNotItsFoot() {
        let document = TranscriptDocument(metrics: .phone, width: 390)
        document.setItems((0..<60).map { TranscriptItem(id: "item-\($0)", role: .assistant, kind: .text, string: "Paragraph \($0) of a long chat.") })
        let viewport = TranscriptViewport(document: document)
        viewport.pinsFoot = true
        viewport.setHeight(700)
        viewport.scrollToBottom()
        viewport.scroll(by: -600)
        let foot = viewport.offset + 700
        viewport.setHeight(400)
        #expect(abs(viewport.offset + 400 - foot) < 0.5 && !viewport.followsBottom)
        viewport.setHeight(700)
        #expect(abs(viewport.offset + 700 - foot) < 0.5)

        // At the end the end stays; at the top there is nothing to bring down.
        viewport.scrollToBottom()
        viewport.setHeight(400)
        #expect(viewport.isAtBottom && viewport.followsBottom)
        viewport.setOffset(0, byReader: true)
        viewport.setHeight(700)
        #expect(viewport.offset == 0)
    }

    @MainActor @Test func theLastItemOfAListTheChatGoesOnAfterIsNotItsEnd() {
        let document = TranscriptDocument(metrics: .mac, width: 700)
        let items = (0..<60).map { TranscriptItem(id: "item-\($0)", role: .assistant, kind: .text, string: "Paragraph \($0) of a long chat.") }
        document.setItems(Array(items.prefix(20)))
        let viewport = TranscriptViewport(document: document)
        viewport.setHeight(200)
        viewport.goesOn = true
        func more(_ count: Int) {
            let reading = viewport.readingAnchor
            document.setItems(Array(items.prefix(count)))
            viewport.restore(reading)
            _ = viewport.frame()
        }
        viewport.setOffset(viewport.maxOffset, byReader: true)
        _ = viewport.frame()
        #expect(viewport.isAtBottom && !viewport.followsBottom)
        let place = viewport.offset
        more(40)
        #expect(abs(viewport.offset - place) < 0.5 && !viewport.isAtBottom, "\(viewport.offset) was \(place)")

        viewport.rideToEnd(still: true)
        more(60)
        #expect(viewport.followsBottom && viewport.isAtBottom)

        // Nothing came after all: they are at the chat's end.
        viewport.scroll(by: -50)
        viewport.scroll(by: 50)
        #expect(!viewport.followsBottom)
        viewport.goesOn = false
        #expect(viewport.followsBottom)
    }

    /// Selection as a web page does it: a double-click drag extends by whole words, forward across messages and
    /// backward from the pressed word; a triple click on a code line takes that line; copy writes the rendered
    /// text (no markdown markers, a blank line between messages); an edit above keeps the selection on its text.
    @Test func selectionExtendsLikeAWebPageAndCopiesRenderedText() throws {
        let document = TranscriptDocument(metrics: .mac, width: 700)
        document.setItems([
            TranscriptItem(id: "u", role: .user, kind: .text, text: Array("Please **rename** the helper".utf8)),
            TranscriptItem(id: "a", role: .assistant, kind: .text,
                           text: Array("Done.\n\n```swift\nlet a = 1\nlet b = 2\n```\n".utf8)),
        ])
        func find(_ needle: String) throws -> TranscriptPosition {
            for block in 0..<document.blockCount {
                let range = (document.displayText(block) as NSString).range(of: needle)
                if range.location != NSNotFound { return TranscriptPosition(block: block, index: range.location) }
            }
            throw CocoaError(.fileReadUnknown)
        }
        func inside(_ needle: String, by offset: Int = 2) throws -> TranscriptPosition {
            var position = try find(needle)
            position.index += offset
            return position
        }

        let forward = TranscriptSelectionDrag(at: try inside("rename"), .word, in: document)
            .selection(to: try inside("Done"), in: document)
        #expect(forward.text(in: document) == "rename the helper\n\nDone")

        let backward = TranscriptSelectionDrag(at: try inside("helper"), .word, in: document)
            .selection(to: try inside("Please"), in: document)
        #expect(backward.text(in: document) == "Please rename the helper")

        let line = TranscriptSelectionDrag(at: try inside("let b"), .paragraph, in: document)
            .selection(to: try inside("let b"), in: document)
        #expect(line.text(in: document) == "let b = 2")

        let extended = TranscriptSelectionDrag(extending: line, .character).selection(to: try find("let a"), in: document)
        #expect(extended.text(in: document) == "let a = 1\n")

        // The first message is edited into two Markdown paragraphs (a typed prompt stays one block): the selection
        // in the reply stays on "let b = 2".
        let firstBlocks = document.itemRange(ofItem: 0)
        document.replaceItem(at: 0, with: TranscriptItem(id: "u", role: .user, kind: .text,
                                                         text: Array("Please **rename**\n\nthe helper".utf8)))
        #expect(document.itemRange(ofItem: 0).count == 2)
        let moved = try #require(line.replacingBlocks(firstBlocks, with: document.itemRange(ofItem: 0).count))
        #expect(moved.text(in: document) == "let b = 2")
    }

    /// Copy writes what the web pane's copy writes (selectionCopy.ts, transcriptSelectionCopy.ts): Markdown as
    /// the plain text with clean HTML beside it for prose; the page's own copy (the text as drawn, code kept
    /// monospaced in the HTML) inside code and across a tool call; a code card copied whole as a fence when a
    /// selection across messages runs through it.
    @Test func copyWritesMarkdownLikeTheWebPane() throws {
        let document = TranscriptDocument(metrics: .mac, width: 700)
        document.setItems([
            TranscriptItem(id: "a", role: .assistant, kind: .text,
                           text: Array("## Plan\n\nRename **the helper** and see [docs](https://example.com).\n\n- one\n- two\n".utf8)),
            TranscriptItem(id: "b", role: .assistant, kind: .text,
                           text: Array("Then:\n\n```swift\nlet a = 1\nlet b = 2\n```\n\nDone.\n".utf8)),
            TranscriptItem(id: "t", role: .assistant, kind: .tool, title: "Run tests", status: .completed,
                           text: Array("ok 3 passed\n".utf8)),
            TranscriptItem(id: "c", role: .assistant, kind: .text, text: Array("All **green**.\n".utf8)),
        ])
        func find(_ needle: String) throws -> TranscriptPosition {
            for block in 0..<document.blockCount {
                let range = (document.displayText(block) as NSString).range(of: needle)
                if range.location != NSNotFound { return TranscriptPosition(block: block, index: range.location) }
            }
            throw CocoaError(.fileReadUnknown)
        }
        func end(of needle: String) throws -> TranscriptPosition {
            var position = try find(needle)
            position.index += (needle as NSString).length
            return position
        }

        // Part of one paragraph: inline formatting rebuilt from the runs, no paragraph wrapper.
        let inline = TranscriptSelection(anchor: try find("the helper"), focus: try end(of: "docs"))
            .clipboard(in: document)
        #expect(inline.plain == "**the helper** and see [docs](https://example.com)")
        #expect(inline.html == "<strong>the helper</strong> and see <a href=\"https://example.com\">docs</a>")

        // From the heading through the list: whole blocks copy their Markdown as written.
        let blocks = TranscriptSelection(anchor: try find("Plan"), focus: try end(of: "two")).clipboard(in: document)
        #expect(blocks.plain == "## Plan\n\nRename **the helper** and see [docs](https://example.com).\n\n- one\n- two")

        // Inside one message, code is the page's copy: the text as drawn.
        let code = TranscriptSelection(anchor: try find("let a"), focus: try end(of: "let b")).clipboard(in: document)
        #expect(code.plain == "let a = 1\nlet b")
        #expect(code.html == "<pre style=\"font-family: ui-monospace, SFMono-Regular, Menlo, monospace; margin: 0\">let a = 1</pre>"
            + "<pre style=\"font-family: ui-monospace, SFMono-Regular, Menlo, monospace; margin: 0\">let b</pre>")

        // Across messages, the code card the selection runs through copies whole, fenced.
        let across = TranscriptSelection(anchor: try find("two"), focus: try end(of: "Done")).clipboard(in: document)
        #expect(across.plain == "- two\n\nThen:\n\n```swift\nlet a = 1\nlet b = 2\n```\n\nDone")

        // Across a tool call, the page's copy: the text as drawn, without the call's header button.
        let tool = TranscriptSelection(anchor: try find("Done"), focus: try end(of: "green")).clipboard(in: document)
        // As Chromium's own copy writes: a blank line on leaving the reply's last paragraph, one newline after the
        // tool's output (verifier on 9fd0e4a, React's page copy).
        #expect(tool.plain == "Done.\n\nok 3 passed\nAll green")
        #expect(!tool.plain.contains("Run tests"))
        // Its HTML keeps the reply's markup, as a browser's own copy does.
        #expect(tool.html?.contains("<strong>green</strong>") == true)
    }

    /// Inline code's chip takes room as CSS padding does: it sits between the spaces beside it, not over them
    /// (verifier on bc01a06: Metal drew "Step[on]more" tight where React draws "Step on more" with room).
    @Test func inlineCodeChipTakesItsOwnRoom() throws {
        let document = TranscriptDocument(metrics: .mac, width: 700)
        document.setItems([TranscriptItem(id: "a", role: .assistant, kind: .text, text: Array("Step `on` more\n".utf8))])
        let laid = document.laidBlock(0).block
        #expect(laid.text == "Step on more")
        let line = try #require(laid.lines.first)
        let chip = try #require(laid.rects.first { $0.color == ColorRole.inlineCodeBackground.rawValue }).rect
        // Where each character's glyph is drawn and how far it advances, as the line lays it.
        var glyphs: [Int: (x: CGFloat, advance: CGFloat)] = [:]
        for run in (CTLineGetGlyphRuns(line.line) as? [CTRun]) ?? [] {
            let count = CTRunGetGlyphCount(run)
            var positions = [CGPoint](repeating: .zero, count: count), advances = [CGSize](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
            CTRunGetAdvances(run, CFRange(location: 0, length: count), &advances)
            CTRunGetStringIndices(run, CFRange(location: 0, length: count), &indices)
            for i in 0..<count { glyphs[indices[i]] = (line.origin.x + positions[i].x, advances[i].width) }
        }
        let spaceBefore = try #require(glyphs[4]), code = try #require(glyphs[5]), last = try #require(glyphs[6])
        let spaceAfter = try #require(glyphs[7])
        // The space before keeps a space's width (the one after, which carries no padding), and the code text has room.
        let spaceEnd = spaceBefore.x + spaceAfter.advance
        #expect(chip.minX >= spaceEnd - 0.5, "chip \(chip) over the space before it, which ends at \(spaceEnd)")
        #expect(chip.minX <= code.x - 2, "chip \(chip) gives the code at \(code.x) no room before it")
        #expect(chip.maxX >= last.x + last.advance - 0.5, "chip \(chip) gives the code no room after it")
        #expect(chip.maxX <= spaceAfter.x + 0.5, "chip \(chip) over the space after it at \(spaceAfter.x)")
    }

    /// Emphasis follows the web pane's inline rules (markdownModel.ts INLINE_RE): a single `*` or `_` is italic only
    /// on word boundaries, `__` is never bold, so identifiers and arithmetic stay as written (verifier on bc01a06:
    /// Metal turned `__init__` and the rest of the line bold).
    @Test func emphasisKeepsIdentifiersAndArithmetic() throws {
        let document = TranscriptDocument(metrics: .mac, width: 2_000)
        let source = "keep __init__ and snake_case_name, 2*3 = 6 and a*b*c, a *real* word, an _it_ word, **bold**"
        document.setItems([TranscriptItem(id: "a", role: .assistant, kind: .text, text: Array((source + "\n").utf8))])
        #expect(document.displayText(0)
            == "keep __init__ and snake_case_name, 2*3 = 6 and a*b*c, a real word, an it word, bold")
    }

    /// A prompt is Markdown only when the web pane renders it as Markdown (promptMarkdown.ts): a typed prompt is drawn
    /// as typed, one block with its line breaks and its asterisks, and page copy leaves it with one newline, as
    /// Chromium leaves the pane's `cv-user__typed` span; a Markdown prompt ends in a paragraph and a blank line
    /// (verifier on 9fd0e4a: React wrote a blank line after a Markdown prompt, one newline after a typed one).
    @Test func typedAndMarkdownPromptsCopyAsThePageDoes() throws {
        func copy(prompt: String, from needle: String) throws -> (plain: String, document: TranscriptDocument) {
            let document = TranscriptDocument(metrics: .mac, width: 700)
            document.setItems([
                TranscriptItem(id: "u", role: .user, kind: .text, text: Array(prompt.utf8)),
                TranscriptItem(id: "t", role: .assistant, kind: .tool, title: "Run tests", status: .completed,
                               text: Array("ok 3 passed\n".utf8)),
                TranscriptItem(id: "a", role: .assistant, kind: .text, text: Array("All green.\n".utf8)),
            ])
            let start = try #require((0..<document.blockCount).lazy.compactMap { block -> TranscriptPosition? in
                let range = (document.displayText(block) as NSString).range(of: needle)
                return range.location == NSNotFound ? nil : TranscriptPosition(block: block, index: range.location)
            }.first)
            let last = document.blockCount - 1
            let end = TranscriptPosition(block: last, index: (document.displayText(last) as NSString).length)
            return (TranscriptSelection(anchor: start, focus: end).clipboard(in: document).plain, document)
        }

        let typed = try copy(prompt: "fix the snake_case *now*\nthen ship", from: "*now*")
        #expect(typed.document.displayText(0) == "fix the snake_case *now*\nthen ship")
        #expect(typed.plain == "*now*\nthen ship\nok 3 passed\nAll green.")

        let markdown = try copy(prompt: "read [the docs](https://example.com) first", from: "first")
        #expect(markdown.plain == "first\n\nok 3 passed\nAll green.")
    }
}
