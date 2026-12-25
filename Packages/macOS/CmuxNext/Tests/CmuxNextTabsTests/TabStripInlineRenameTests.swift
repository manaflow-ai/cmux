import AppKit
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// Inline rename in `TabStripView` (used by the screen bar): clicks inside the active rename field
/// reach the text field / field editor instead of committing the rename, clicking outside into
/// another view does not clobber that view's first responder, and keyboard finish (Return / Escape)
/// reports `byKeyboard == true` so controllers can restore focus to the content.
@MainActor @Suite(.serialized, .closesItsWindows) struct TabStripInlineRenameTests {
    private func makeStrip() -> (TabStripView, NSWindow) {
        _ = NSApplication.shared
        let tabs = [
            TabItem(id: TabID("s1"), title: "Screen 1"),
            TabItem(id: TabID("s2"), title: "Screen 2"),
        ]
        let model = TabStripModel(tabs: tabs, selectedID: TabID("s1"), style: .chrome)
        let strip = TabStripView(model: model, isPaneTabRow: false)
        strip.renamesOnDoubleClick = true
        strip.frame = NSRect(x: 0, y: 40, width: 480, height: TabStripView.preferredHeight)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 100), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 100))
        root.addSubview(strip)
        window.contentView = root
        window.orderFrontRegardless()
        strip.layoutSubtreeIfNeeded()
        return (strip, window)
    }

    @Test func hitTestDelegatesToInlineRenameFieldWhenActive() throws {
        let (strip, window) = makeStrip()
        defer { window.closeAfterTest() }
        strip.beginInlineRename(TabID("s1"))
        let field = try #require(strip.inlineRenameField)
        let root = try #require(window.contentView)

        let insideField = field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: root)
        let hit = try #require(strip.hitTest(insideField))
        #expect(hit === field || hit.isDescendant(of: field),
                "clicks inside the inline rename field must hit the field or its editor, not the strip")

        let secondCell = try #require(strip.cells[TabID("s2")])
        let onSecondTab = strip.tabsClip.convert(NSPoint(x: secondCell.frame.midX, y: secondCell.frame.midY), to: root)
        #expect(strip.hitTest(onSecondTab) === strip, "clicks outside the rename field still hit the strip")
    }

    @Test func clickOutsideEndsRenameWithoutClobberingFirstResponder() throws {
        let (strip, window) = makeStrip()
        defer { window.closeAfterTest() }
        let otherField = NSTextField(frame: NSRect(x: 10, y: 6, width: 160, height: 22))
        window.contentView?.addSubview(otherField)

        var committed: [(TabID, String)] = []
        var ended: [Bool] = []
        strip.model.intentHandler = { intent in
            if case let .renameCommitted(id, name) = intent { committed.append((id, name)) }
        }
        strip.onRenameEnded = { ended.append($0) }

        strip.beginInlineRename(TabID("s1"))
        let field = try #require(strip.inlineRenameField)
        field.stringValue = "Renamed"

        window.makeFirstResponder(otherField)
        #expect(strip.inlineRenameField == nil)
        #expect(committed.count == 1 && committed[0].0 == TabID("s1") && committed[0].1 == "Renamed")
        #expect(ended == [false])
        let responder = window.firstResponder
        let keptOtherField = responder === otherField
            || ((responder as? NSTextView)?.delegate as? NSView) === otherField
        #expect(keptOtherField, "ending tab inline rename on focus loss must not reset first responder to nil")
    }

    @Test func keyboardFinishFiresOnRenameEndedWithTrue() throws {
        let (strip, window) = makeStrip()
        defer { window.closeAfterTest() }
        var committed: [(TabID, String)] = []
        var ended: [Bool] = []
        strip.model.intentHandler = { intent in
            if case let .renameCommitted(id, name) = intent { committed.append((id, name)) }
        }
        strip.onRenameEnded = { ended.append($0) }

        strip.beginInlineRename(TabID("s1"))
        let field1 = try #require(strip.inlineRenameField)
        field1.stringValue = "Build"
        let editor1 = try #require(field1.currentEditor() as? NSTextView)
        let delegate1 = try #require(field1.delegate)
        _ = delegate1.control?(field1, textView: editor1, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        #expect(strip.inlineRenameField == nil)
        #expect(committed.count == 1 && committed[0].1 == "Build")
        #expect(ended == [true])

        strip.beginInlineRename(TabID("s2"))
        let field2 = try #require(strip.inlineRenameField)
        field2.stringValue = "Discarded"
        let editor2 = try #require(field2.currentEditor() as? NSTextView)
        let delegate2 = try #require(field2.delegate)
        _ = delegate2.control?(field2, textView: editor2, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        #expect(strip.inlineRenameField == nil)
        #expect(committed.count == 1, "Escape must not commit")
        #expect(ended == [true, true])
    }
}
