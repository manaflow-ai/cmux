import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

/// Focusing the omnibar moves nothing (user, 2026-10-27, "after focus on
/// omnibar there is layout shift"): the chip, the field, the badges and the
/// address text keep their frames and pixels; only the fill and ring change.
@MainActor
@Suite(.closesItsWindows)
struct OmnibarFocusLayoutShiftTests {
    private let address = "https://github.com/manaflow-ai/cmuxterm-hq"

    private func bar() -> (AddressBarView, NSWindow) {
        let bar = AddressBarView()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView!.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor, constant: 10),
            bar.widthAnchor.constraint(equalToConstant: 840),
            bar.topAnchor.constraint(equalTo: window.contentView!.topAnchor, constant: 20),
        ])
        bar.update(url: URL(string: address), security: .secure)
        bar.setBookmarkStar(.off)
        window.contentView!.layoutSubtreeIfNeeded()
        return (bar, window)
    }

    /// The pixel box of the field's text (its opaque glyph pixels), in
    /// backing pixels from the field's top left.
    private func inkBox(_ field: NSView) -> (minX: Int, minY: Int, maxX: Int, maxY: Int)? {
        field.superview?.layoutSubtreeIfNeeded()
        guard let rep = field.bitmapImageRepForCachingDisplay(in: field.bounds) else { return nil }
        field.cacheDisplay(in: field.bounds, to: rep)
        var box: (minX: Int, minY: Int, maxX: Int, maxY: Int)?
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 {
                box = (min(box?.minX ?? x, x), min(box?.minY ?? y, y), max(box?.maxX ?? x, x), max(box?.maxY ?? y, y))
            }
        }
        return box
    }

    private func profile(_ field: NSView, _ scale: Int) -> String {
        let w = Int(field.bounds.width) * scale, h = Int(field.bounds.height) * scale
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return "none" }
        rep.size = field.bounds.size
        field.cacheDisplay(in: field.bounds, to: rep)
        var out: [String] = [], mass = 0.0, moment = 0.0
        for x in 0..<w {
            var column = 0.0, peak = 0.0
            for y in 0..<h { let a = Double(rep.colorAt(x: x, y: y)?.alphaComponent ?? 0); column += a; peak = max(peak, a) }
            mass += column; moment += column * Double(x)
            if x < 14 * scale { out.append(String(format: "%.2f/%.2f", column, peak)) }
        }
        return String(format: "mass %.2f centroid %.3f ", mass, mass > 0 ? moment / mass : -1) + out.joined(separator: " ")
    }

    private struct Frames: Equatable {
        var chip: NSRect
        var field: NSRect
        var star: NSRect
    }

    private func frames(_ bar: AddressBarView) -> Frames {
        bar.layoutSubtreeIfNeeded()
        return Frames(chip: bar.pageInfoAnchor.frame, field: bar.field.frame, star: bar.starButton.frame)
    }

    /// The text at rest and while editing sits on the same pixels: the
    /// resting cell and the field editor lay the line out the same way.
    @Test func focusingKeepsTheAddressOnTheSamePixels() throws {
        let (bar, window) = bar()
        defer { window.closeAfterTest() }
        // At rest the compact URL drops the scheme; editing shows the full
        // address. Write the full address at rest too, so only the drawing differs.
        bar.field.write(address, style: .plain)
        let rest = try #require(inkBox(bar.field))
        let restFrames = frames(bar)

        bar.focus()
        let editor = try #require(bar.field.currentEditor() as? NSTextView)
        #expect(bar.isEditing)
        // The same text, no selection highlight and no caret, so only the glyphs count.
        try #require(editor.string == address)
        editor.selectedTextAttributes = [:]
        editor.insertionPointColor = .clear
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        let editing = try #require(inkBox(bar.field))

        for scale in [1, 2] {
            print("INKDIAG window scale \(window.backingScaleFactor) editor tk2 \(editor.textLayoutManager != nil) origin \(editor.convert(editor.textContainerOrigin, to: bar.field)) title \(String(describing: bar.field.cell?.titleRect(forBounds: bar.field.bounds))) bounds \(bar.field.bounds) font \(String(describing: editor.font))")
            print("INKDIAG \(scale)x editing \(profile(bar.field, scale))")
        }
        window.makeFirstResponder(nil)
        bar.field.write(address, style: .plain)
        for scale in [1, 2] { print("INKDIAG \(scale)x rest \(profile(bar.field, scale))") }
        #expect(frames(bar) == restFrames, "chip, field and star keep their frames")
        #expect(editing.minX == rest.minX, "text left edge: rest \(rest.minX) px, editing \(editing.minX) px")
        #expect(editing.minY == rest.minY, "text top: rest \(rest.minY) px, editing \(editing.minY) px")
        #expect(editing.maxY == rest.maxY, "text bottom: rest \(rest.maxY) px, editing \(editing.maxY) px")
    }

    /// Temporary: which text the editing field draws after its text changes.
    @Test func inkDiagnosticAfterATextChange() throws {
        let (bar, window) = bar()
        defer { window.closeAfterTest() }
        let short = "github.com/manaflow-ai/cmuxterm-hq"
        func pass() { window.layoutIfNeeded(); window.displayIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        bar.field.write(short, style: .plain)
        print("TEXTDIAG rest short \(profile(bar.field, 1).prefix(40))")
        bar.field.write(address, style: .plain)
        print("TEXTDIAG rest full \(profile(bar.field, 1).prefix(40))")
        bar.focus()
        let editor = try #require(bar.field.currentEditor() as? NSTextView)
        editor.selectedTextAttributes = [:]
        editor.insertionPointColor = .clear
        func say(_ name: String) { print("TEXTDIAG \(name): string \(editor.string) drawn \(profile(bar.field, 1).prefix(40))") }
        say("focused")
        editor.string = short
        say("editor.string = short, at once"); pass(); say("editor.string = short, after a display pass")
        bar.field.write(address, style: .plain); pass(); say("app write full, after a display pass")
        bar.field.write(short, style: .plain)
        say("app write short, at once"); pass(); say("app write short, after a display pass")
        editor.setSelectedRange(NSRange(location: 0, length: (editor.string as NSString).length))
        editor.insertText("x", replacementRange: editor.selectedRange())
        say("typed x, at once"); pass(); say("typed x, after a display pass")
    }

    /// The bar's own subviews keep their frames through focus and blur.
    @Test func focusAndBlurKeepEveryFrame() {
        let (bar, window) = bar()
        defer { window.closeAfterTest() }
        let rest = frames(bar)
        bar.focus()
        #expect(frames(bar) == rest)
        window.makeFirstResponder(nil)
        #expect(frames(bar) == rest)
    }

    // MARK: A click on a page whose chip has a label (Lawrence 2026-10-30, msg 18159)

    /// "for omnibar there is layout shift when i click it too to start typing into it." Chromium keeps
    /// the security chip's text ("Not secure", "File") while the omnibox is focused and drops it only
    /// once the user types (`LocationIconView::GetShowText` -> `OmniboxView::IsEditingOrEmpty`, which
    /// is user input in progress or an empty box). The focusing click and Cmd-L move nothing.
    private func labeledBar(_ address: String, _ security: BrowserSecurityState) -> (AddressBarView, NSWindow) {
        let (bar, window) = bar()
        bar.update(url: URL(string: address), security: security)
        window.contentView!.layoutSubtreeIfNeeded()
        return (bar, window)
    }

    /// The bar's own focusing press, as in `OmnibarMouseDownLatencyTests` (the field's text tracking
    /// runs AppKit's modal loop, which a unit test cannot feed): press and release in one call.
    private func click(_ bar: AddressBarView, in window: NSWindow) throws {
        let area = bar.textArea
        let point = bar.convert(NSPoint(x: area.midX, y: area.maxY - 1), to: nil)
        let event = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                                                    timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                    clickCount: 1, pressure: 1))
        bar.mouseDown(with: event)
    }

    @Test(arguments: [("http://neverssl.com/online", BrowserSecurityState.insecure),
                      ("file:///Users/me/notes/plan.md", BrowserSecurityState.none)])
    func aFocusingClickMovesNothingOnALabeledChip(_ address: String, _ security: BrowserSecurityState) throws {
        let (bar, window) = labeledBar(address, security)
        defer { window.closeAfterTest() }
        let rest = frames(bar)
        #expect(rest.chip.width > 40, "the chip shows its text label at rest (\(rest.chip.width) pt wide)")
        try click(bar, in: window)
        #expect(bar.isEditing)
        #expect(frames(bar) == rest, "the click moved the chip, field or star: rest \(rest), focused \(frames(bar))")
    }

    @Test func cmdLMovesNothingOnALabeledChip() {
        let (bar, window) = labeledBar("http://neverssl.com/online", .insecure)
        defer { window.closeAfterTest() }
        let rest = frames(bar)
        bar.focus()
        #expect(bar.isEditing)
        #expect(frames(bar) == rest)
    }

    /// Typing is user input in progress: the chip then describes the input (Chromium drops the
    /// label there too), so the field may grow.
    @Test func typingDropsTheLabel() {
        let (bar, window) = labeledBar("http://neverssl.com/online", .insecure)
        defer { window.closeAfterTest() }
        let rest = frames(bar)
        bar.debugType("swift")
        bar.layoutSubtreeIfNeeded()
        #expect(bar.pageInfoAnchor.frame.width < rest.chip.width)
    }
}
