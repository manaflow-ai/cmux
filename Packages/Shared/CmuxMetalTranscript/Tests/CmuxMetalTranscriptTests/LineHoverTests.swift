#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// What the page's lines and buttons do under the pointer (conversation.css `.cv-tool:hover`, `.cv-worked.is-toggle:hover`,
/// `.cv-iconbtn:hover`, turnChanges.css `.acpmux-edited-head`). 6a9900de drew a grey plate behind a line and took a press only as
/// far as its chevron.
@MainActor @Suite("Lines and buttons under the pointer")
struct LineHoverTests {
    private struct Drawn {
        var plates = 0, fills: [SIMD4<Float>] = []
        var words: [SIMD4<Float>] = [], icons: [SIMD4<Float>] = []
        func count(_ ink: SIMD4<Float>) -> Int { words.filter { $0 == ink }.count }
    }

    /// The frame with the pointer at `point` (nil: nowhere), and what it is on. `revealed`: with what the first line shows under it.
    private func drawn(_ host: PaneHost, at point: CGPoint?, pressed: Bool = false, revealed: Bool = false) -> Drawn {
        let surface = host.view.surface
        var overlay = TranscriptRenderer.Overlay(control: point.flatMap { surface.viewport.control(at: $0) }, controlPressed: pressed)
        if revealed { overlay.rows = [(blocks: 0..<1, ink: 1)] }
        surface.renderer.build(surface.viewport.frame().blocks, document: host.document, overlay: overlay, scale: 1, width: 800)
        var drawn = Drawn()
        for quad in surface.renderer.instances {
            switch quad.kind & 0xFF {
            case 0: drawn.words.append(quad.color)
            case 2:
                drawn.plates += 1
                drawn.fills.append(quad.color)
            case 4: drawn.icons.append(quad.color)
            default: break
            }
        }
        return drawn
    }

    /// The control at `point`, by its row and action.
    private func hit(_ host: PaneHost, _ point: CGPoint) -> String? {
        host.view.surface.viewport.control(at: point).flatMap { host.document.control($0) }.map { "\($0.itemID) \($0.control.action)" }
    }

    /// A call's words light, its icon, chevron, counts and "failed" stay as they are, and nothing is drawn behind it, held down or not.
    @Test func aCallsWordsLightAndNothingElseOfItDoes() throws {
        let host = try PaneHost(items: [PageLineTests.line("call", "Edited beds.txt") { ($0.counts, $0.word) = (["+3", "-1"], "failed") }])
        let renderer = host.view.surface.renderer, end = CGPoint(x: 770, y: 48)
        let rest = drawn(host, at: nil), hover = drawn(host, at: end), held = drawn(host, at: end, pressed: true)
        #expect(hit(host, end) == "call toggle")
        #expect(rest.plates == hover.plates && rest.plates == held.plates)
        #expect(rest.icons == hover.icons && rest.icons.count == 2)
        let text = renderer.color(MacColor.text.index), words = renderer.color(MacColor.activity.index)
        #expect(rest.count(text) == 0 && rest.count(words) > 0)
        #expect(hover.count(text) == rest.count(words) && hover.count(words) == 0)
        #expect(held.words == hover.words)
        for own in [MacColor.diffAddCount, .diffDeleteCount, .failure] {
            let ink = renderer.color(own.index)
            #expect(rest.count(ink) > 0 && hover.count(ink) == rest.count(ink))
        }
    }

    /// "Worked for" lights with its chevron, anywhere in its 32 px row: over its words, under them, and at the column's end.
    @Test func workedForLightsAllOfIt() throws {
        let host = try PaneHost(items: [PageLineTests.line("fold", "Worked for 12s", kind: .head),
                                        TranscriptItem(id: "a", role: .assistant, kind: .text, string: "The beds are ready.")])
        let renderer = host.view.surface.renderer, words = try #require(host.view.surface.viewport.frame().blocks.first)
        let middle = CGFloat(words.y) + (try #require(words.block.icons.first)).rect.midY
        let text = renderer.color(MacColor.text.index), rest = drawn(host, at: nil)
        for y in [middle - 15, middle, middle + 15] {
            let at = CGPoint(x: 700, y: y), hover = drawn(host, at: at)
            #expect(hit(host, at) == "fold toggle", "\(y - middle)")
            #expect(hover.plates == rest.plates && hover.icons == [text] && rest.icons != [text])
            #expect(hover.words.allSatisfy { $0 == text })
        }
        #expect(hit(host, CGPoint(x: 700, y: middle + 17)) == nil)
    }

    /// All of an edited-files card's head opens it, with a wash behind the head and its chevron lit; Undo is a button of its own.
    @Test func theWholeHeadOfAnEditedCardOpensIt() throws {
        let title = MacAgentPaneMarks.edit + ["Edited beds.txt", "+3", "-1", "", "", "/garden/beds.txt", "Undo", ""].joined(separator: MacAgentPaneMarks.field)
        let host = try PaneHost(items: [TranscriptItem(id: "card", role: .assistant, kind: .diff, title: title, string: "")])
        let renderer = host.view.surface.renderer, head = try #require(host.view.surface.viewport.frame().blocks.first)
        let undo = try #require(head.block.controls.first { $0.action == "undo" }).rect.offsetBy(dx: 0, dy: CGFloat(head.y))
        let text = renderer.color(MacColor.text.index), muted = renderer.color(MacColor.muted.index)
        let rest = drawn(host, at: nil)
        #expect(rest.icons == [muted, muted, text])
        let tile = CGPoint(x: 50, y: undo.midY), over = drawn(host, at: tile)
        #expect(hit(host, tile) == "card toggle" && over.plates == rest.plates + 1)
        #expect(over.icons == [muted, text, text] && over.words == rest.words)
        let button = CGPoint(x: undo.midX, y: undo.midY), undoing = drawn(host, at: button)
        #expect(hit(host, button) == "card undo" && undoing.icons == rest.icons && undoing.plates == rest.plates + 1)
        // The wash is under the file's tile, Undo's over the card.
        let wash = try #require(head.block.rects.firstIndex { $0.color == MacColor.controlHover.index })
        #expect(head.block.rects[wash + 1].color == MacColor.editBox.index)
    }

    /// Each of a few quick clicks on a line opens or closes it, and none that went more than 4 px before its release does; a button
    /// takes any that ends on it.
    @Test func everyClickThatStaysOpensOrCloses() throws {
        let title = MacAgentPaneMarks.edit + ["Edited beds.txt", "+3", "-1", "", "", "/garden/beds.txt", "Undo", ""].joined(separator: MacAgentPaneMarks.field)
        let host = try PaneHost(items: [PageLineTests.line("call", "Read beds.txt"), TranscriptItem(id: "card", role: .assistant, kind: .diff, title: title, string: "")])
        var ran: [String] = []
        host.view.onControl = { item, action in ran.append("\(item) \(action)") }
        // A press is on what the last frame drew.
        _ = host.view.surface.viewport.frame()
        let line = CGPoint(x: 500, y: 48)
        for count in 1...3 {
            try host.press(line, count: count)
            try host.release(line, count: count)
        }
        #expect(ran == ["call toggle", "call toggle", "call toggle"] && host.view.surface.selection == nil)
        ran = []
        try host.press(line)
        try host.release(CGPoint(x: 505, y: 48))
        #expect(ran.isEmpty)
        try host.press(line)
        try host.release(CGPoint(x: 503, y: 50))
        #expect(ran == ["call toggle"])
        let head = try #require(host.view.surface.viewport.frame().blocks.last)
        let undo = try #require(head.block.controls.first { $0.action == "undo" }).rect.offsetBy(dx: 0, dy: CGFloat(head.y))
        try host.press(CGPoint(x: undo.minX + 4, y: undo.midY))
        try host.release(CGPoint(x: undo.maxX - 4, y: undo.midY))
        #expect(ran == ["call toggle", "card undo"])
    }

    /// A closed card's counts give way, in the time the page takes, to what a press on its head does; not on Undo, and after a press
    /// not before the pointer left and came back.
    @Test func aClosedCardsCountsGiveWayToWhatAPressDoes() throws {
        let fields = ["Edited beds.txt", "+3", "-1", "", "", "/garden/beds.txt", "Undo", "", "View changes"]
        let title = MacAgentPaneMarks.edit + fields.joined(separator: MacAgentPaneMarks.field)
        let host = try PaneHost(items: [TranscriptItem(id: "card", role: .assistant, kind: .diff, title: title, string: "")])
        let surface = host.view.surface, head = try #require(surface.viewport.frame().blocks.first)
        #expect(head.block.text == "Edited beds.txt")
        let undo = try #require(head.block.controls.first { $0.action == "undo" }).rect.offsetBy(dx: 0, dy: CGFloat(head.y))
        let (tile, button) = (CGPoint(x: 50, y: undo.midY), CGPoint(x: undo.midX, y: undo.midY))
        /// How much of the counts and of the words shows at `now`.
        func shown(_ now: Double) -> [Float] {
            var overlay = TranscriptRenderer.Overlay()
            overlay.swaps = surface.reveal.inks(now, cards: true, swaps: true, host.document.blocks(of:))
            surface.renderer.build(surface.viewport.frame().blocks, document: host.document, overlay: overlay, scale: 1, width: 800)
            func most(_ ink: MacColor) -> Float {
                let ink = surface.renderer.color(ink.index)
                return surface.renderer.instances.filter { $0.kind & 0xFF == 0 && $0.color.x == ink.x && $0.color.y == ink.y && $0.color.z == ink.z }
                    .map { $0.color.w / ink.w }.max() ?? 0
            }
            return [most(.editAdd), most(.muted)]
        }
        #expect(shown(0) == [1, 0])
        surface.hover(at: tile, now: 10)
        let half = shown(10.06)
        #expect(half[0] > 0 && half[0] < 1 && abs(half[0] + half[1] - 1) < 0.01, "\(half)")
        #expect(shown(10.2) == [0, 1])
        surface.hover(at: button, now: 11)
        #expect(shown(12) == [1, 0])
        surface.hover(at: tile, now: 13)
        surface.swapped = "card"
        surface.hover(at: tile, now: 14)
        #expect(shown(15) == [1, 0])
        // Undo is on the head: by way of it the pointer has not left.
        surface.hover(at: button, now: 15.2)
        surface.hover(at: tile, now: 15.4)
        #expect(shown(15.9) == [1, 0])
        surface.hover(at: nil, now: 16)
        surface.hover(at: tile, now: 17)
        #expect(shown(18) == [0, 1])
    }

    /// A sender's name that opens their chat is a button on the line: under the pointer it lights alone, in the text's ink on a stronger
    /// chip, and the line's age stays away; beside it a press opens the message. A name with no chat is the line's.
    @Test func aSendersNameLightsAlone() throws {
        func line(_ sender: String) -> TranscriptItem {
            let fields = ["received", "shed", "The beds are ready.", "1", "1700000000000", sender]
            return TranscriptItem(id: "m", role: .assistant, kind: .tool, title: MacAgentPaneMarks.card + fields.joined(separator: MacAgentPaneMarks.field), text: [])
        }
        let host = try PaneHost(items: [line("Open shed's chat")]), surface = host.view.surface
        let block = try #require(surface.viewport.frame().blocks.first)
        let name = try #require(block.block.controls.first { $0.action == "sender" })
        #expect(name.label == "Open shed's chat" && name.radius == 8 && name.rect.height == 16)
        let on = CGPoint(x: name.rect.midX, y: CGFloat(block.y) + name.rect.midY), beside = CGPoint(x: name.rect.maxX + 30, y: on.y)
        #expect(hit(host, on) == "m sender" && hit(host, beside) == "m toggle")
        let text = surface.renderer.color(MacColor.text.index), ink = surface.renderer.color(MacColor.agentTagInk.index)
        let wash = SIMD4(text.x, text.y, text.z, 0.16)
        let rest = drawn(host, at: beside), lit = drawn(host, at: on)
        #expect(rest.count(ink) == 4 && rest.count(text) == 0 && !rest.fills.contains(wash))
        #expect(lit.count(text) == 4 && lit.count(ink) == 0 && lit.fills.contains(wash) && lit.icons == rest.icons)
        #expect(!lit.fills.contains(surface.renderer.color(MacColor.agentTag.index)))
        /// How much of the line's age shows a while after the pointer came to `point`.
        func age(_ point: CGPoint, _ now: Double) -> Float {
            surface.hover(at: point, now: now)
            return surface.reveal.inks(now + 1, cards: false, host.document.blocks(of:)).first?.ink ?? 0
        }
        #expect(age(beside, 10) == 1)
        #expect(age(on, 20) == 0)
        #expect(age(beside, 30) == 1)

        let plain = try PaneHost(items: [line("")]), only = try #require(plain.view.surface.viewport.frame().blocks.first)
        #expect(only.block.controls.map(\.action) == ["toggle"] && only.block.rects.map(\.radius) == [4])
    }

    /// Reply stands before the line's age and shows with it; it alone lights under the pointer, and the message's words make room for it.
    @Test func replyShowsAtTheLinesEndWithItsAge() throws {
        func host(_ reply: [String]) throws -> PaneHost {
            let fields = ["received", "shed", String(repeating: "The beds are ready for the seeds. ", count: 20), "1", "1700000000000", ""] + reply
            return try PaneHost(items: [TranscriptItem(id: "m", role: .assistant, kind: .tool,
                                                       title: MacAgentPaneMarks.card + fields.joined(separator: MacAgentPaneMarks.field), text: [])])
        }
        let with = try host(["Reply", "answer"]), surface = with.view.surface
        let block = try #require(surface.viewport.frame().blocks.first)
        let reply = try #require(block.block.controls.first { $0.action == "answer" })
        let line = try #require(block.block.controls.first { $0.action == "toggle" })
        #expect(reply.label == "Reply" && reply.rect.midY == line.rect.midY)
        let shownLater = with.document.inked(block.block.glyphs).filter(\.revealsOnHover)
        let words = shownLater.filter { CGFloat($0.x) < reply.rect.maxX }.map { CGFloat($0.x) }, age = shownLater.filter { CGFloat($0.x) >= reply.rect.maxX }
        let first = try #require(words.first)
        #expect(words.count == 5 && abs(first - reply.rect.minX) < 1.5)
        let gap = CGFloat(try #require(age.first).x) - reply.rect.maxX
        #expect(gap >= 2 && gap < 4, "\(gap)")
        // As much room as Reply and what is around it take.
        let plain = try #require(try host([]).view.surface.viewport.frame().blocks.first)
        func end(_ line: LaidBlock) throws -> CGFloat { try #require(line.controls.first { $0.action == "toggle" }).rect.maxX }
        let given = try end(plain.block) - end(block.block), needed = reply.rect.width + 10
        #expect(given > needed - 12 && given < needed + 12, "\(given) for \(needed)")

        let on = CGPoint(x: reply.rect.midX, y: CGFloat(block.y) + reply.rect.midY), beside = CGPoint(x: 200, y: on.y)
        #expect(hit(with, on) == "m answer" && hit(with, beside) == "m toggle")
        let text = surface.renderer.color(MacColor.text.index)
        let lit = drawn(with, at: on, revealed: true), rest = drawn(with, at: beside, revealed: true)
        #expect(lit.count(text) - rest.count(text) == 5 && lit.fills == rest.fills && lit.words.count == rest.words.count)
        #expect(drawn(with, at: nil).words.count == rest.words.count - shownLater.count)
    }

    /// An error card's plain button takes the accent at 10 % (`.cv-turn-auth-action:hover`), not the grey of an icon's button.
    @Test func aFailuresButtonIsWashedInTheAccent() throws {
        let fields = ["error", "The model is busy.", "again=Try again=1\tmodel=Switch model=0", "529"]
        let title = MacAgentPaneMarks.card + fields.joined(separator: MacAgentPaneMarks.field)
        let host = try PaneHost(items: [TranscriptItem(id: "e", role: .assistant, kind: .tool, title: title, text: [])])
        let block = try #require(host.view.surface.viewport.frame().blocks.first)
        let button = try #require(block.block.controls.first { $0.action == "model" })
        let point = CGPoint(x: button.rect.midX, y: CGFloat(block.y) + button.rect.midY)
        #expect(hit(host, point) == "e model")
        let text = host.view.surface.renderer.color(MacColor.text.index), wash = SIMD4(text.x, text.y, text.z, 0.1)
        #expect(!drawn(host, at: nil).fills.contains(wash) && drawn(host, at: point).fills.filter { $0 == wash }.count == 1)
    }

    /// An icon's button has the app's button corner, a circle's at most, and its icon takes the text's ink under the pointer.
    @Test func anIconsButtonHasTheAppsCorner() throws {
        let presenter = MacAgentPanePresenter()
        func corners() throws -> [Float] {
            let document = TranscriptDocument(metrics: .mac, width: 800, presenter: presenter)
            document.setItems([TranscriptItem(id: "a", role: .assistant, kind: .text, string: "```swift\nlet bed = 1\n```\n")])
            let buttons = (0..<document.blockCount).flatMap { document.laidBlock($0).block.controls }
            #expect(buttons.allSatisfy { $0.hoverInk == MacColor.text.index })
            return buttons.map(\.radius)
        }
        #expect(try Set(corners()) == [9])
        presenter.buttonCorner = 5
        #expect(try Set(corners()) == [5])
        presenter.buttonCorner = 40
        #expect(try Set(corners()) == [13])
    }
}
#endif
