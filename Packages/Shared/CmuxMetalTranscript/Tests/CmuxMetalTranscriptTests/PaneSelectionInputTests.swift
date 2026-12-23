#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import CoreText
import Testing

/// Selection on the Mac pane at its event boundary, as the web pane's page does it: real mouse events into the view,
/// the selection's text and clipboard out (the verifier on 558bb23 compared each with React's).
@MainActor @Suite("Pane selection input")
struct PaneSelectionInputTests {
    /// A drag from a paragraph through a table into a code card highlights the table's cells and copies them as the
    /// page's own copy writes a table: cells split by tabs, rows by newlines (Metal skipped the table: no highlight,
    /// and the copy went from the paragraph straight to the code card's "Python").
    @Test func aDragThroughATableHighlightsAndCopiesItsCells() throws {
        let host = try PaneHost(text: "Plan the atlas height.\n\n| step | ms | state |\n|---|---|---|\n| token | 1190 | ok |\n"
            + "| review | 4512 | ok |\n\n```python\nprint(1)\nprint(2)\n```\n")
        let table = try #require((0..<host.document.blockCount).first { host.document.blocks[$0].kind == .table })
        #expect(host.document.displayText(table) == "step\tms\tstate\ntoken\t1190\tok\nreview\t4512\tok")

        try host.drag(from: host.find("atlas"), to: host.end(of: "print(1)"))
        let copied = try #require(host.view.surface.selectionClipboard)
        #expect(copied.plain == "atlas height.\n\n\n\nstep\tms\tstate\ntoken\t1190\tok\nreview\t4512\tok\nPython\n\n\nprint(1)")
        #expect(copied.html?.contains("<tr><td>token</td><td>1190</td><td>ok</td></tr>") == true)

        // Every cell is lit: the selection's quads over the table's rows, one or more per cell.
        let surface = host.view.surface
        let visible = surface.viewport.frame().blocks
        let laidTable = try #require(visible.first { $0.index == table })
        surface.renderer.build(visible, document: host.document, overlay: .init(), scale: 1, width: 800)
        let unselected = surface.renderer.instances.filter { $0.kind == 2 }.map(\.color)
        surface.renderer.build(visible, document: host.document, overlay: .init(selection: surface.selection), scale: 1,
                               width: 800)
        let top = Float(laidTable.y), bottom = Float(laidTable.y + Double(laidTable.block.height))
        let lit = surface.renderer.instances.filter {
            $0.kind == 2 && !unselected.contains($0.color) && $0.origin.y >= top && $0.origin.y + $0.size.y <= bottom
        }
        #expect(lit.count >= 9, "\(lit.count) highlights over the table's 9 cells")
    }

    /// A double click on a word in a table's cell selects that word: the press finds the cell under the pointer, not
    /// the first cell of its row.
    @Test func aDoubleClickInATableCellSelectsItsWord() throws {
        let host = try PaneHost(text: "| step | ms | state |\n|---|---|---|\n| review | 4512 | ok |\n")
        try host.click(host.find("4512", offset: 2), count: 2)
        #expect(host.view.surface.selectedText == "4512")
    }

    /// A word ends at a full stop, as it does on the page, but for one between two figures. A step by words stops there too.
    @Test(arguments: [("example.com", 2, "example"), ("example.com", 9, "com"), ("example.com", 7, "."), ("3.14", 0, "3.14"), ("v1.2", 3, "v1.2"), ("oak.", 1, "oak")])
    func aWordEndsAtAFullStop(word: String, offset: Int, selected: String) throws {
        let host = try PaneHost(items: [TranscriptItem(id: "a", role: .assistant, kind: .text, rich: PageReply([.paragraph(PageWords([PageSpan("See \(word) first")]))]).rich)])
        let at = try host.find(word, offset: offset), unit = host.document.unit(at: at, .word)
        let text = host.document.displayText(at.block) as NSString
        #expect(text.substring(with: NSRange(location: unit.lower.index, length: unit.upper.index - unit.lower.index)) == selected)
    }

    /// A double click on a list item's word copies the word alone, as a range inside one `<li>` does on the page: no
    /// list marker in the plain text and no list in the HTML (Metal copied "- Transcript" and `<ul><li>`).
    @Test func aDoubleClickOnAListWordCopiesTheWordAlone() throws {
        let host = try PaneHost(text: "- Land `change` text frame except metal that so can so.\n"
            + "- Transcript scroll glyph block except except before code w\n")
        try host.click(host.find("Transcript", offset: 3), count: 2)
        let copied = try #require(host.view.surface.selectionClipboard)
        #expect(copied.plain == "Transcript")
        #expect(copied.html == "Transcript")
    }

    /// A shift-click after a plain click selects from the click's caret to the shift-click, as on a web page (Metal
    /// selected nothing: the click left no selection to extend). The copy matches React's.
    @Test func aShiftClickExtendsFromTheCaretOfAPlainClick() throws {
        let host = try PaneHost(text: "- Land `change` text frame except metal that so can so.\n"
            + "- Transcript scroll glyph block except except before code w\n")
        try host.click(host.find("Land"), count: 1)
        #expect(host.view.surface.selection == nil)
        try host.click(host.end(of: "before"), count: 1, shift: true)
        let copied = try #require(host.view.surface.selectionClipboard)
        #expect(copied.plain == "- Land `change` text frame except metal that so can so.\n"
            + "- Transcript scroll glyph block except except before")
        #expect(copied.html?.hasPrefix("<ul><li>") == true)
    }

    /// A triple click (three presses, click counts 1, 2 and 3) selects the whole paragraph under the pointer, all of
    /// its wrapped lines and nothing of the next paragraph.
    @Test func aTripleClickSelectsTheParagraph() throws {
        let paragraph = "The atlas keeps one shelf per glyph height, so a reply that mixes code, prose and a table "
            + "packs its glyphs without a second pass over the shelves, and the renderer reads them back by id."
        let host = try PaneHost(text: paragraph + "\n\nThe next paragraph stays out.\n")
        let block = try host.find("renderer")
        let laid = host.document.laidBlock(block.block).block
        #expect(laid.lines.count > 1, "the paragraph wraps, so the press is on a later line")
        try host.click(block, count: 3)
        #expect(host.view.surface.selectedText == paragraph)
        #expect(host.view.surface.selectionClipboard?.plain == paragraph)
    }

    /// "Received 2 messages" lights its words under the pointer and never draws a plate behind the row: not while it
    /// is pressed, and not after the click opened it with the pointer still on it, as React's group head
    /// (MessageGroupHead.css: "it lights its words, never a plate behind them"; Metal kept a fill under it after the
    /// click).
    @Test func aMessageGroupHeadLeavesNoPlateAfterItsClick() throws {
        let fields = ["received-group", "Received 2 messages", "0"].joined(separator: MacAgentPaneMarks.field)
        let head = TranscriptItem(id: "u1", role: .assistant, kind: .tool, title: MacAgentPaneMarks.card + fields, text: [])
        let host = try PaneHost(items: [head])
        var ran: [String] = []
        host.view.onControl = { item, action in ran.append("\(item) \(action)") }
        let surface = host.view.surface
        /// The frame's fills (plates and cards) and the other quads' colours, as the surface's overlay draws them now.
        func frame(_ overlay: TranscriptRenderer.Overlay) -> (plates: Int, inks: [SIMD4<Float>]) {
            let visible = surface.viewport.frame().blocks
            surface.renderer.build(visible, document: host.document, overlay: overlay, scale: 1, width: 800)
            let quads = surface.renderer.instances
            return (quads.filter { $0.kind == 2 }.count, quads.filter { $0.kind != 2 }.map(\.color))
        }
        func shown() -> (plates: Int, inks: [SIMD4<Float>]) {
            frame(.init(control: surface.hoveredControl, controlPressed: surface.controlPressed))
        }
        let row = try #require(surface.viewport.frame().blocks.first)
        let words = try #require(row.block.controls.last)  // the words' control (the mark has its own before it)
        let at = CGPoint(x: words.rect.minX + 30, y: CGFloat(row.y) + words.rect.midY)
        let rest = frame(.init())

        try host.press(at)
        #expect(surface.controlPressed)
        #expect(shown().plates == rest.plates, "pressed, the row drew a plate")
        #expect(shown().inks != rest.inks, "pressed, the row's words did not light")
        try host.release(at)
        #expect(ran == ["u1 toggle"])
        // The host opens it (the feed's replace), the pointer still on its line.
        host.view.replaceItem(at: 0, with: TranscriptItem(id: "u1", role: .assistant, kind: .tool,
                                                          title: head.title + MacAgentPaneMarks.open, text: []))
        #expect(surface.hoveredControl != nil)
        #expect(!surface.controlPressed)
        #expect(shown().plates == frame(.init()).plates, "after the click, the row kept a plate")
    }

    /// Code draws in the pane's code face, Menlo (appearance.ts `codeFontFamily`, the terminal's family, "Menlo" when
    /// none is set): 61 characters of a code card are 440.7 px wide as React draws them, so lines wrap at the same
    /// words (Metal drew SF Mono, 450 px where React's ink was 439). Diff and Shell lines draw in the same font.
    @Test func codeIsAsWideAsTheReactPanes() throws {
        let line = String(repeating: "abcdefghij", count: 6) + "k"
        let document = TranscriptDocument(metrics: .mac, width: 800, presenter: MacAgentPanePresenter())
        document.setItems([TranscriptItem(id: "a", role: .assistant, kind: .text, text: Array("```\n\(line)\n```\n".utf8))])
        let code = try #require((0..<document.blockCount).first { document.displayText($0) == line })
        let laid = try #require(document.laidBlock(code).block.lines.first)
        let width = CTLineGetTypographicBounds(laid.line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(laid.line)
        #expect(abs(width - 61 * 1233 / 2048 * 12) < 0.5, "61 code characters are \(width) px wide")
    }
}

extension TranscriptDocument {
    /// Those of `glyphs` that draw something: a space, a line's end and the room for an icon are placed as glyphs too.
    func inked(_ glyphs: [PlacedGlyph]) -> [PlacedGlyph] {
        glyphs.filter { placed in
            var glyph = CGGlyph(placed.glyph)
            return !CTFontGetBoundingRectsForGlyphs(context.fonts.font(placed.font), .horizontal, &glyph, nil, 1).isEmpty
        }
    }
}

extension TranscriptRenderer {
    /// Draws a pixel a point, and each of the pack's icons, which the app gives it, as a white square.
    func drawsIcons() {
        atlas.reset(scale: 1)
        atlas.iconSource = { _, size, scale in
            let context = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context?.fill(CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale))
            return context?.makeImage()
        }
    }
}

/// A Mac pane view in a window that is never shown (no focus taken), with real mouse events for its presses.
@MainActor
struct PaneHost {
    let view: MetalTranscriptNSView
    let window: NSWindow
    var document: TranscriptDocument { view.surface.document }

    init(text: String) throws {
        try self.init(items: [TranscriptItem(id: "a", role: .assistant, kind: .text, text: Array(text.utf8))])
    }

    init(items: [TranscriptItem]) throws {
        view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.borderless],
                          backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.setFrameSize(NSSize(width: 800, height: 600))
        view.surface.renderer.drawsIcons()
        view.setItems(items)
    }

    func find(_ needle: String, offset: Int = 0) throws -> TranscriptPosition {
        for block in 0..<document.blockCount {
            let range = (document.displayText(block) as NSString).range(of: needle)
            if range.location != NSNotFound { return TranscriptPosition(block: block, index: range.location + offset) }
        }
        throw CocoaError(.fileReadUnknown)
    }

    func end(of needle: String) throws -> TranscriptPosition { try find(needle, offset: (needle as NSString).length) }

    /// The view point over `position`: its line's middle, at the caret's x.
    func point(_ position: TranscriptPosition) throws -> CGPoint {
        let visible = try #require(view.surface.viewport.frame().blocks.first { $0.index == position.block })
        let line = try #require(visible.block.lines.first {
            position.index >= $0.range.location && position.index <= NSMaxRange($0.range)
        })
        let x = line.origin.x + CTLineGetOffsetForStringIndex(line.line, position.index, nil)
        return view.inView(CGPoint(x: x, y: CGFloat(visible.y) + (line.top + line.bottom) / 2))
    }

    private func event(_ type: NSEvent.EventType, at point: CGPoint, count: Int, shift: Bool = false) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil),
                                        modifierFlags: shift ? [.shift] : [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count,
                                        pressure: type == .leftMouseUp ? 0 : 1))
    }

    /// `count` presses at `position`, as a real multi-click arrives (each with its click count, 1 up to `count`).
    func click(_ position: TranscriptPosition, count: Int, shift: Bool = false) throws {
        let at = try point(position)
        for clicks in 1...count {
            view.mouseDown(with: try event(.leftMouseDown, at: at, count: clicks, shift: shift))
            view.mouseUp(with: try event(.leftMouseUp, at: at, count: clicks, shift: shift))
        }
    }

    /// A key pressed while the transcript has the keyboard.
    func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], _ characters: String = "") throws {
        view.keyDown(with: try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code)))
    }

    /// Lets a glide under way arrive.
    func settle() {
        let viewport = view.surface.viewport
        while viewport.isJumping { viewport.ride(now: ProcessInfo.processInfo.systemUptime + 10) }
    }

    /// A press at view point `at`, and its release there.
    func press(_ at: CGPoint, count: Int = 1) throws { view.mouseDown(with: try event(.leftMouseDown, at: at, count: count)) }
    func release(_ at: CGPoint, count: Int = 1) throws { view.mouseUp(with: try event(.leftMouseUp, at: at, count: count)) }

    func drag(from start: TranscriptPosition, to end: TranscriptPosition) throws {
        let from = try point(start), to = try point(end)
        view.mouseDown(with: try event(.leftMouseDown, at: from, count: 1))
        for step in 1...8 {
            let t = CGFloat(step) / 8
            let at = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
            view.mouseDragged(with: try event(.leftMouseDragged, at: at, count: 1))
        }
        view.mouseUp(with: try event(.leftMouseUp, at: to, count: 1))
    }
}
#endif
