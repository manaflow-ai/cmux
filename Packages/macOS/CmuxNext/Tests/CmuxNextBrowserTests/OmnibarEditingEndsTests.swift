import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

/// An address longer than its field, while it edits (Lucas 2026-12-05, the tab row's field: "blur the ends here ...
/// and make sure that my cursor shows at the last letter"). The field editor draws a long line one line padding (2 pt)
/// right of where AppKit sizes its frame for it, so the frame cut the last 2 pt of the address and the caret after
/// the last letter stood outside the clip; both ends were cut hard. The frame holds the line, a hidden end fades as
/// the resting address does, and the caret stays clear of a fade.
@MainActor
@Suite(.closesItsWindows)
struct OmnibarEditingEndsTests {
    /// A focused 520 pt bar on layers, as in the app, showing `address`.
    private func editing(_ address: String = OmnibarLongAddressTests.longAddress) throws -> (bar: AddressBarView, editor: OmnibarFieldEditor, window: NSWindow) {
        let bar = AddressBarView()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        let content = try #require(window.contentView)
        content.wantsLayer = true
        content.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            bar.widthAnchor.constraint(equalToConstant: 520),
            bar.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
        ])
        bar.update(url: try #require(URL(string: address)), security: .secure)
        bar.field.wantsLayer = true
        content.layoutSubtreeIfNeeded()
        bar.focus()
        return (bar, try #require(bar.field.editor, "setup: the field does not edit"), window)
    }

    private func facts(_ editor: OmnibarFieldEditor) -> String {
        let clip = editor.superview
        return "editor \(editor.frame), clip frame \(clip?.frame ?? .zero) bounds \(clip?.bounds ?? .zero), container origin \(editor.textContainerOrigin), "
            + "selection \(editor.selectedRange()), line \(String(describing: editor.lineOverflow()))"
    }

    /// The caret after the last letter shows, and so does the last letter: the line's end is inside the field's text
    /// box and inside the editor's own bounds, where the editor cuts its text.
    @Test func theLastLetterAndTheCaretAfterItShow() throws {
        let (bar, editor, window) = try editing()
        defer { window.closeAfterTest() }
        let end = (editor.string as NSString).length
        editor.moveToEndOfLine(nil)
        #expect(editor.selectedRange() == NSRange(location: end, length: 0))
        let line = try #require(editor.lineOverflow())
        let clip = try #require(editor.superview)
        let caret = try #require(editor.caretX(at: end))
        #expect(line.hiddenLeading > 0, "setup: the address is no longer than the field (\(facts(editor)))")
        #expect(line.hiddenTrailing == 0, "\(line.hiddenTrailing) pt of the address's end are hidden past the field (\(facts(editor)))")
        #expect(caret <= line.box.upperBound && caret + 1 <= clip.frame.maxX, "the caret after the last letter is at x \(caret) pt, outside the field (\(facts(editor)))")
        let inkEnd = editor.convert(NSPoint(x: line.ink.upperBound, y: 0), from: bar.field).x
        #expect(inkEnd <= editor.bounds.maxX, "the editor's bounds (to \(editor.bounds.maxX) pt) cut the line's end at \(inkEnd) pt (\(facts(editor)))")
    }

    /// Typed at the end, the address keeps its end and its caret in the field.
    @Test func typingAtTheEndKeepsTheEndInTheField() throws {
        let (_, editor, window) = try editing()
        defer { window.closeAfterTest() }
        editor.moveToEndOfLine(nil)
        for letter in ["/", "p", "u", "l", "l", "s"] {
            editor.insertText(letter, replacementRange: editor.selectedRange())
            let line = try #require(editor.lineOverflow())
            let caret = try #require(editor.caretX(at: editor.selectedRange().location))
            #expect(line.hiddenTrailing == 0 && caret <= line.box.upperBound, "after \"\(letter)\" the line's end is hidden (\(facts(editor)))")
        }
    }

    /// The fade is a mask on the field's layer: over the end alone while the line shows from its start (focus selects
    /// the whole address), over the start alone at the line's end, and gone when the field stops editing.
    @Test func theHiddenEndsFade() throws {
        let (bar, editor, window) = try editing()
        defer { window.closeAfterTest() }
        let layer = try #require(bar.field.layer, "setup: the field has no layer")
        let alphas = { (editor.overflowFade.colors as? [CGColor])?.map(\.alpha) }
        #expect(layer.mask === editor.overflowFade, "no fade over a long address shown from its start (\(facts(editor)))")
        #expect(alphas()?.first == 1 && alphas()?.last == 0, "from its start the line fades at its end alone: \(String(describing: alphas()))")

        editor.moveToEndOfLine(nil)
        #expect(layer.mask === editor.overflowFade, "no fade over a long address shown to its end (\(facts(editor)))")
        #expect(alphas()?.first == 0 && alphas()?.last == 1, "at its end the line fades at its start alone: \(String(describing: alphas()))")

        window.makeFirstResponder(nil)
        #expect(bar.field.currentEditor() == nil, "setup: the field still edits")
        #expect(layer.mask == nil, "the fade stayed on the resting field, which fades its own line")
    }

    /// An aborted edit takes the editor out of the field with no end-of-editing report: the fade comes off too.
    @Test func anAbortedEditDropsTheFade() throws {
        let (bar, editor, window) = try editing()
        defer { window.closeAfterTest() }
        let layer = try #require(bar.field.layer, "setup: the field has no layer")
        try #require(layer.mask === editor.overflowFade, "setup: no fade over a long address")
        bar.field.abortEditing()
        #expect(layer.mask == nil, "the fade stayed on the field after an aborted edit")
    }

    /// An address that fits has no fade.
    @Test func aShortAddressHasNoFade() throws {
        let (bar, editor, window) = try editing(OmnibarLongAddressTests.shortAddress)
        defer { window.closeAfterTest() }
        editor.moveToEndOfLine(nil)
        #expect(bar.field.layer?.mask == nil, "a fade over an address that fits (\(facts(editor)))")
    }

    /// The caret never stands inside a fade, where it would fade too: walking the whole address back and forth, the
    /// line moves so the caret is a fade's width clear of an end that hides text.
    @Test func theCaretStaysClearOfAFadingEnd() throws {
        let (_, editor, window) = try editing()
        defer { window.closeAfterTest() }
        let end = (editor.string as NSString).length
        editor.moveToEndOfLine(nil)
        var inAFade: [String] = []
        func check(_ step: String) throws {
            let index = editor.selectedRange().location
            let line = try #require(editor.lineOverflow())
            let caret = try #require(editor.caretX(at: index))
            try #require(line.fade > 0, "setup: the omnibar's cell has no fade width")
            if line.hiddenLeading > 0, caret < line.box.lowerBound + line.fade - 0.01 { inAFade.append("\(step) to \(index): caret \(caret) in the start's fade") }
            if line.hiddenTrailing > 0, caret > line.box.upperBound - line.fade + 0.01 { inAFade.append("\(step) to \(index): caret \(caret) in the end's fade") }
        }
        for _ in 0..<end { editor.moveLeft(nil); try check("left") }
        #expect(editor.selectedRange().location == 0 && editor.lineOverflow()?.scrolled == 0, "the caret at the start shows the line from its start (\(facts(editor)))")
        for _ in 0..<end { editor.moveRight(nil); try check("right") }
        #expect(inAFade.isEmpty, "\(inAFade.count) caret places inside a fade, first: \(inAFade.prefix(3)) (\(facts(editor)))")
        #expect(editor.lineOverflow()?.hiddenTrailing == 0, "back at the end the line's end shows (\(facts(editor)))")
    }
}
