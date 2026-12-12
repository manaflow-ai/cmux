import AppKit
@testable import CmuxHomeCore
import Foundation
import Testing
@testable import MessagesLabHome

/// The Chief chat's message box wraps its text inside the part of the field it shows, before the send button, and
/// shows every character it holds (https://github.com/manaflow-ai/cmux/issues/76203: the end of a long line ran
/// into a blank gap before the send button, where the typed text was not shown). Each test types into the real Home
/// view (HomeChatRig) key by key and checks the field's geometry after every key.
@MainActor @Suite(.serialized) struct ComposerTextWidthTests {
    @MainActor struct Box {
        let rig: HomeChatRig
        var compose: ComposeView { rig.view.controller.demo!.compose }
        var field: FieldTextView { compose.textView.view }

        /// One key at a time, a display frame after each, as a person types; `each` runs after every key.
        func type(_ text: String, each: (String) -> Void = { _ in }) {
            if rig.window.firstResponder !== field { _ = rig.window.makeFirstResponder(field) }
            for c in text {
                field.insertText(String(c), replacementRange: field.selectedRange())
                rig.frame()
                each(field.string)
            }
        }

        /// The field's TextKit 1 lines: their count and the right edge of the widest one's glyphs.
        func layout() -> (count: Int, maxX: CGFloat, lastLine: CGRect) {
            guard let lm = field.layoutManager, field.textLayoutManager == nil, let tc = field.textContainer else { return (0, 0, .zero) }
            lm.ensureLayout(for: tc)
            var count = 0, maxX: CGFloat = 0, last = CGRect.zero
            lm.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: lm.numberOfGlyphs)) { rect, used, _, _, _ in
                count += 1
                maxX = max(maxX, used.maxX)
                last = rect
            }
            return (count, maxX, last)
        }

        /// The text view and its container against the width the field shows (the clip's, or the scroll view's
        /// content when that is narrower), nil when they agree.
        func wrapWidthFault() -> String? {
            let tv = compose.textView
            let shown = min(tv.clip.bounds.width, tv.scrollView.contentSize.width)
            let container = (field.textContainer?.size.width ?? 0) + 2 * field.textContainerInset.width
            // The container wraps the lines; AppKit rounds the text view's own frame to the zoomed window's pixels
            // (up to 1/zoom pt on a 1x display), which moves no glyph.
            guard abs(container - shown) > 0.01 else { return nil }
            return "view \(field.frame.width) container \(container) shown \(shown)"
        }

        /// Everything wrong with the field now, empty when it is right.
        func faults() -> [String] {
            let tv = compose.textView
            let clip = tv.clip.frame
            var out: [String] = []
            let l = layout()
            // The text view lays its lines out at the width it shows: nothing runs under the clip's edge.
            let inset = field.textContainerInset.width
            if l.maxX + inset > clip.width + 0.5 { out.append("a line runs \(l.maxX + inset - clip.width) pt past the clip (\(clip.width) wide)") }
            if let w = wrapWidthFault() { out.append(w) }
            // The clip ends before the send button, and is the field's text width.
            let send = rig.view.controller.host.sendButton.frame
            if !rig.view.controller.host.sendButton.isHidden, clip.maxX > send.minX + 0.5 {
                out.append("the clip ends at \(clip.maxX), under the send button from \(send.minX)")
            }
            if abs(clip.width - compose.textWidth) > 0.5 { out.append("clip \(clip.width) but the field's text width is \(compose.textWidth)") }
            // The field is as tall as the lines it shows (a line short and the last one hides under the field).
            let height = min(ComposeView.height(lines: max(l.count, 1), chips: false), ComposeView.maxHeight)
            if abs(compose.fieldHeight - height) > 0.5 { out.append("\(l.count) lines but the field is \(compose.fieldHeight) pt (\(height) for them)") }
            // The caret's line shows.
            let visible = tv.scrollView.contentView.bounds
            let caretLine = l.lastLine.offsetBy(dx: 0, dy: field.textContainerInset.height)
            if l.count > 0, caretLine.maxY > visible.maxY + 0.5 || caretLine.minY < visible.minY - 0.5 {
                out.append("the caret's line \(caretLine) is out of the field's view \(visible)")
            }
            return out
        }
    }

    private func box(width: CGFloat, zoom: CGFloat = 1) async throws -> Box {
        _ = NSApplication.shared
        let rig = try await HomeChatRig(history: 0, width: width)
        if zoom != 1 { rig.view.zoom = zoom }
        rig.frame()
        return Box(rig: rig)
    }

    /// A word with no spaces is broken by character: the same check at every key.
    static let longWord = String(repeating: "abcdefghijklmnopqrstuvwxyz", count: 8)
    static let sentence = "there should also be a button to connect github via an app as well here and we should have the setup available here and if the github app is installed we are also able to do more things with it"

    private func typeChecked(_ b: Box, _ text: String, _ label: String) {
        var first: (String, [String])?
        b.type(text) { typed in
            let f = b.faults()
            if first == nil, !f.isEmpty { first = (typed, f) }
        }
        if let (typed, f) = first {
            Issue.record("\(label): after \(typed.count) characters: \(f.joined(separator: "; "))")
        }
    }

    /// One long line with no spaces, typed key by key: it wraps before the send button and shows every character.
    @Test(arguments: [(500.0, 1.0), (700.0, 1.0), (1100.0, 1.0), (700.0, 0.85), (700.0, 1.5), (1100.0, 1.5)])
    func aLongWordWrapsBeforeTheSendButtonAtEveryKey(_ width: Double, _ zoom: Double) async throws {
        let b = try await box(width: CGFloat(width), zoom: CGFloat(zoom))
        defer { b.rig.stop() }
        typeChecked(b, Self.longWord, "width \(width) zoom \(zoom)")
    }

    /// Words, key by key, at the widths and zooms above.
    @Test(arguments: [(700.0, 1.0), (1100.0, 0.85), (1100.0, 1.5)])
    func aSentenceWrapsBeforeTheSendButtonAtEveryKey(_ width: Double, _ zoom: Double) async throws {
        let b = try await box(width: CGFloat(width), zoom: CGFloat(zoom))
        defer { b.rig.stop() }
        typeChecked(b, Self.sentence, "width \(width) zoom \(zoom)")
    }

    /// A zoom change and window resizes with text in the field keep its lines inside the clip.
    @Test(arguments: [0.85, 1.5])
    func zoomAndResizeKeepTheLinesInsideTheClip(_ zoom: Double) async throws {
        let b = try await box(width: 1100, zoom: CGFloat(zoom))
        defer { b.rig.stop() }
        b.type(Self.sentence)
        b.rig.view.zoom = CGFloat(zoom + 0.25); b.rig.frame()
        #expect(b.faults().isEmpty, "zoomed in: \(b.faults())")
        b.rig.view.zoom = CGFloat(zoom); b.rig.frame()
        #expect(b.faults().isEmpty, "zoomed back: \(b.faults())")
        for w in stride(from: 1100.0, through: 900, by: -13) { b.rig.resize(width: w) }
        for w in stride(from: 900.0, through: 1100, by: 17) { b.rig.resize(width: w) }
        #expect(b.faults().isEmpty, "resized: \(b.faults())")
        typeChecked(b, Self.longWord, "after resizes, zoom \(zoom)")
    }

    /// An empty field in a divider drag that goes out and comes back to where it began takes its width at the drag's
    /// end, and a long line typed then wraps before the send button. Before, the drag's last step left the width of
    /// the step before it waiting, the drag's end placed that one, and the text wrapped in a narrower field.
    @Test(arguments: [1.0, 1.5])
    func aDragThatComesBackLeavesTheFieldsWidth(_ zoom: Double) async throws {
        let b = try await box(width: 1000, zoom: CGFloat(zoom))
        defer { b.rig.stop() }
        let before = b.compose.textView.clip.frame
        b.rig.view.followPaneResize(true)
        b.rig.resize(width: 1080)
        b.rig.resize(width: 1000)
        b.rig.view.followPaneResize(false)
        b.rig.frame()
        #expect(b.compose.textView.widthWaiting == nil, "a width still waits after the drag ended")
        #expect(b.compose.textView.clip.frame == before, "the drag's end left the clip at \(b.compose.textView.clip.frame), was \(before)")
        typeChecked(b, Self.longWord, "after a drag out and back, zoom \(zoom)")
    }

    /// A drag that narrows an empty field and widens it again, then text: the same at every key.
    @Test func aDragInThenOutThenALongWord() async throws {
        let b = try await box(width: 1000)
        defer { b.rig.stop() }
        b.rig.view.followPaneResize(true)
        for w in stride(from: 1000.0, through: 700, by: -50) { b.rig.resize(width: w) }
        for w in stride(from: 700.0, through: 950, by: 50) { b.rig.resize(width: w) }
        b.rig.view.followPaneResize(false)
        b.rig.frame()
        #expect(b.faults().isEmpty, "after the drag: \(b.faults())")
        typeChecked(b, Self.longWord, "after a drag in and out")
    }

    /// A wrap width left behind (here: the container set wider by hand, as a path that skipped `place` would leave
    /// it) is right again at the next key.
    @Test func aKeyRestoresAWrapWidthLeftBehind() async throws {
        let b = try await box(width: 900)
        defer { b.rig.stop() }
        b.type("hello there")
        try #require(b.faults().isEmpty, "fixture: \(b.faults())")
        let tc = try #require(b.field.textContainer)
        tc.size = NSSize(width: tc.size.width + 120, height: .greatestFiniteMagnitude)
        try #require(b.wrapWidthFault() != nil, "fixture: the container's width did not change")
        b.type("x")
        #expect(b.faults().isEmpty, "the next key left: \(b.faults())")
    }

    /// Keys on the same line in a zoomed chat place the field no more: the check at each key reads the wrap width,
    /// which `place` sets exactly, not the text view's frame AppKit rounds to the window's pixels.
    @Test(arguments: [0.5, 0.85, 1.0, 1.5])
    func keysOnOneLinePlaceNothingInAZoomedChat(_ zoom: Double) async throws {
        let b = try await box(width: 1100, zoom: CGFloat(zoom))
        defer { b.rig.stop() }
        b.type("a")
        let places = b.compose.textView.fullPlaces
        b.type("bcdefghij")
        #expect(b.compose.textView.fullPlaces == places,
                "zoom \(zoom): \(b.compose.textView.fullPlaces - places) places for 9 keys on one line")
        #expect(b.faults().isEmpty, "zoom \(zoom): \(b.faults())")
    }
}
