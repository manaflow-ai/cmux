#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import QuartzCore
import Testing

/// Tooltips (webviews `ui/titleTooltips.ts`, `ui/hoverIntent.ts`): a row's buttons are glyphs alone, and in Metal nothing said what
/// they do, why one is off, or when a message was sent.
@MainActor @Suite("Tooltips")
struct TipTests {
    private static let now = 1_760_000_000_000.0, sent = now - 2 * 3_600_000

    /// A prompt with its buttons, and a reply long enough to scroll.
    private func chat() throws -> PaneHost {
        var ask = TranscriptItem(id: "ask", role: .user, kind: .text, string: "Water the north bed first, please.")
        ask.offer = RowOffer([.init(id: "copy", icon: "action.copy", label: "Copy", help: "Its words and its lists"),
                              .init(id: "fork", icon: "action.fork", label: "Fork from here", isOff: true, tip: "Available when this turn ends"),
                              .init(id: "bookmark", icon: "tabgroup.save", label: "Bookmark this turn")], at: Self.sent, place: .under(2))
        let host = try PaneHost(items: [ask, TranscriptItem(id: "a", role: .assistant, kind: .text, string: String(repeating: "The north bed is wet.\n\n", count: 60))])
        host.document.clock = { Self.now }
        host.view.surface.viewport.setOffset(0, byReader: true)
        _ = host.view.surface.viewport.frame()
        return host
    }

    /// The buttons' boxes in the view, in their order.
    private func boxes(_ host: PaneHost) throws -> [CGRect] {
        let block = try #require(host.view.surface.viewport.frame().blocks.last { !$0.block.controls.isEmpty })
        return try block.block.controls.map { control in
            let plate = try #require(control.plate)
            return plate.offsetBy(dx: 0, dy: CGFloat(block.y))
        }
    }

    private func middle(_ box: CGRect) -> CGPoint { CGPoint(x: box.midX, y: box.midY) }

    /// What a frame at `now` has.
    private func tip(_ host: PaneHost, _ now: Double) -> CGRect? {
        let surface = host.view.surface
        surface.tips.frame(surface.viewport.frame().blocks, width: 800, now: now)
        return surface.tips.shown?.frame
    }

    private func words(_ host: PaneHost, at point: CGPoint) -> String? {
        host.view.surface.viewport.tip(at: point).flatMap { host.document.cachedBlock($0.block)?.tip($0.tip)?.words }
    }

    private func wide(_ words: String) -> CGFloat { MacAgentPanePresenter.lineWidth(words, MacAgentPanePresenter.system(12, bold: false)) + 16 }

    /// Under a button's middle, 4 from it, and 4 from the view's edge at least; over the time.
    @Test func itStandsByWhatItNames() throws {
        let host = try chat(), boxes = try self.boxes(host), tips = host.view.surface.tips
        tips.point(at: middle(boxes[0]), now: 0)
        let copy = try #require(tip(host, 1))
        #expect(copy.minY == (boxes[0].maxY + 4).rounded() && copy.height == 24 && abs(copy.width - wide("Copy")) < 0.01)
        #expect(abs(copy.midX - boxes[0].midX) <= 0.5)
        tips.point(at: middle(boxes[2]), now: 2)
        let bookmark = try #require(tip(host, 3))
        #expect(abs(bookmark.maxX - 796) <= 0.5 && abs(bookmark.width - wide("Bookmark this turn")) < 0.01)
        let time = CGPoint(x: boxes[0].minX - 20, y: boxes[0].midY)
        tips.point(at: time, now: 4)
        let sent = try #require(tip(host, 5))
        #expect(sent.maxY == (boxes[0].minY - 4).rounded() && words(host, at: time) == MacAgentPanePresenter.exactTime(Self.sent))
    }

    /// A button that is off says why in place of its name, and VoiceOver both; what more there is to say of one is VoiceOver's alone.
    @Test func aButtonThatIsOffSaysWhy() throws {
        let host = try chat(), boxes = try self.boxes(host)
        #expect(boxes.map { words(host, at: middle($0)) } == ["Copy", "Available when this turn ends", "Bookmark this turn"])
        host.view.surface.needsDraw = true
        host.view.surface.drawIfNeeded(layer: CAMetalLayer(), showsIndicator: false)
        let buttons = (host.view.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }.filter { $0.accessibilityRole() == .button }
        #expect(buttons.map { $0.accessibilityLabel() } == ["Copy", "Fork from here: Available when this turn ends", "Bookmark this turn"])
        #expect(buttons.map { $0.isAccessibilityEnabled() } == [true, false, true])
        #expect(buttons.first?.accessibilityHelp() == "Its words and its lists")
    }

    /// The first comes after a rest of 250 ms, the next at once until 500 ms after the last one went.
    @Test func theFirstWaitsAndTheNextDoesNot() throws {
        let host = try chat(), boxes = try self.boxes(host).map(middle), tips = host.view.surface.tips
        tips.point(at: boxes[0], now: 10)
        #expect(tip(host, 10.24) == nil && tips.isWaiting)
        #expect(tip(host, 10.25) != nil && !tips.isWaiting)
        tips.point(at: boxes[1], now: 11)
        #expect(tip(host, 11) != nil)
        tips.point(at: nil, now: 12)
        #expect(tip(host, 12) == nil)
        tips.point(at: boxes[0], now: 12.4)
        #expect(tip(host, 12.4) != nil)
        tips.point(at: nil, now: 13)
        tips.point(at: boxes[0], now: 13.6)
        #expect(tip(host, 13.6) == nil && tip(host, 13.85) != nil)
    }

    /// A press or a key puts it away, and it stays away until the pointer was on something else.
    @Test func aPressPutsItAway() throws {
        let host = try chat(), boxes = try self.boxes(host).map(middle), tips = host.view.surface.tips
        tips.point(at: boxes[0], now: 0)
        #expect(tip(host, 1) != nil)
        #expect(tips.dismiss() && tip(host, 2) == nil)
        tips.point(at: CGPoint(x: boxes[0].x + 1, y: boxes[0].y), now: 3)
        #expect(tip(host, 9) == nil && !tips.isWaiting)
        tips.point(at: boxes[1], now: 10)
        #expect(tip(host, 10.1) == nil && tip(host, 10.25) != nil)
        try host.key(53)
        #expect(tip(host, 11) == nil)
    }

    /// A scroll puts it away too, and keeps the next one away until it has ended.
    @Test func aScrollPutsItAway() throws {
        let host = try chat(), tips = host.view.surface.tips
        let first = middle(try boxes(host)[0])
        tips.point(at: first, now: 0)
        #expect(tip(host, 1) != nil)
        host.view.surface.viewport.scroll(by: 8)
        #expect(tip(host, 2) == nil)
        tips.point(at: middle(try boxes(host)[1]), now: 2.1)
        #expect(tip(host, 2.35) == nil && tip(host, 2.41) != nil)
    }

    /// A reply that streams under the row leaves it where it is.
    @Test func anEditElsewhereLeavesIt() throws {
        let host = try chat(), tips = host.view.surface.tips
        tips.point(at: middle(try boxes(host)[0]), now: 0)
        let before = try #require(tip(host, 1))
        host.view.replaceItem(at: 1, with: TranscriptItem(id: "a", role: .assistant, kind: .text, string: String(repeating: "The south bed is dry.\n\n", count: 70)))
        #expect(tip(host, 2) == before)
    }

    /// An edited-files card's line is its file's name: the rest of the path comes up on it, and all of a name that is cut in a file's row.
    @Test func aFilesNameSaysItsPath() throws {
        let path = "notes/beds/north.md", long = String(repeating: "north-bed-", count: 30) + ".md"
        func title(_ mark: String, _ words: String, _ flags: String, _ path: String) -> String {
            mark + [words, "+1", "", flags, "", path, "-", ""].joined(separator: MacAgentPaneMarks.field)
        }
        let host = try PaneHost(items: [TranscriptItem(id: "card", role: .assistant, kind: .diff, title: title(MacAgentPaneMarks.edit, "Edited north.md", "", path), string: ""),
                                        TranscriptItem(id: "file", role: .assistant, kind: .diff, title: title(MacAgentPaneMarks.file, long, "sf", path), string: "")])
        let tips = host.view.surface.viewport.frame().blocks.flatMap(\.block.tips)
        #expect(tips.map(\.words) == [path, long])
    }

    /// A line that has more to say than its words (why a turn tries again) says it over them, and nowhere beside them.
    @Test func aLineSaysMoreOverItsWords() throws {
        var line = TranscriptItem(id: "l", role: .assistant, kind: .tool, title: "Trying again in 5 s", text: [])
        line.tip = "The service is busy"
        let host = try PaneHost(items: [line]), block = try #require(host.view.surface.viewport.frame().blocks.first)
        let tip = try #require(block.block.tips.first), drawn = MacAgentPanePresenter.lineWidth("Trying again in 5 s", MacAgentPanePresenter.system(14, bold: false))
        #expect(tip.words == "The service is busy" && abs(tip.rect.width - drawn) < 2)
        #expect(words(host, at: CGPoint(x: tip.rect.midX, y: tip.rect.midY + CGFloat(block.y))) == "The service is busy")
        #expect(words(host, at: CGPoint(x: tip.rect.maxX + 40, y: tip.rect.midY + CGFloat(block.y))) == nil)
    }

    /// As a browser writes it: a comma before the time, a plain space in it.
    @Test func theExactTimeReadsAsInAPage() {
        let day = DateComponents(calendar: Calendar(identifier: .gregorian), year: 2026, month: 10, day: 20, hour: 22, minute: 16)
        let at = (day.date?.timeIntervalSince1970 ?? 0) * 1000
        #expect(MacAgentPanePresenter.exactTime(at, locale: Locale(identifier: "en_US")) == "Oct 20, 2026, 10:16 PM")
        #expect(MacAgentPanePresenter.exactTime(at, locale: Locale(identifier: "fr_FR")) == "20 oct. 2026, 22:16")
        #expect(MacAgentPanePresenter.exactTime(at, locale: Locale(identifier: "de_DE")) == "20. Okt. 2026, 22:16")
    }
}
#endif
