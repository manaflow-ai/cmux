#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// What stands at the end of a call's line, as measured in React's page: the page it serves, the dot of a result not seen yet, that the
/// reader approved it, and its time. Up to b64034990bc1 only the time was drawn.
@MainActor @Suite("The end of a call's line")
struct CallEndTests {
    private static let right: CGFloat = 784, small = MacAgentPanePresenter.tabular(12, bold: false)

    private static func width(_ words: String) -> CGFloat { MacAgentPanePresenter.lineWidth(words, small) }

    /// A call's line at the clock's 9 s, and its row's top.
    private static func line(_ label: String = "Watered beds", _ change: (inout MacAgentPanePageRow) -> Void) throws -> (block: LaidBlock, top: CGFloat) {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: 800, height: 400))
        view.surface.document.clock = { 9000 }
        view.setItems([PageLineTests.line("call", label, change)])
        let block = view.surface.document.laidBlock(0).block
        return (block, try #require(block.icons.first).rect.minY - 8)
    }

    /// Where the words in `color` begin.
    private static func left(_ block: LaidBlock, _ color: MacColor) throws -> CGFloat {
        CGFloat(try #require(block.glyphs.filter { $0.color == color.index }.map(\.x).min()))
    }

    private static func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.1 }

    @Test func aNewResultIsADotThatSaysSo() throws {
        let (alone, top) = try Self.line { $0.marks.fresh = "New result" }
        let dot = try #require(alone.rects.first { $0.color == MacColor.accent.index })
        #expect(dot.rect == CGRect(x: Self.right - 11, y: top + 13, width: 6, height: 6) && dot.radius == 3)
        let tip = try #require(alone.tips.first)
        #expect(tip.words == "New result" && tip.rect == dot.rect)

        let (approved, _) = try Self.line { ($0.marks.fresh, $0.marks.approved) = ("New result", "Approved") }
        let words = try Self.left(approved, .muted), before = try #require(approved.rects.first { $0.color == MacColor.accent.index })
        #expect(Self.near(words, Self.right - Self.width("Approved")), "\(words)")
        #expect(Self.near(before.rect.maxX, words - 14), "\(before.rect)")
        #expect(approved.controls.first?.label == "Watered beds, New result, Approved")
    }

    /// While the turn waits for it, the call's time stands 8 after "Approved"; both move for no tick.
    @Test func anApprovedCallsTimeStandsAfterThat() throws {
        let (block, _) = try Self.line { ($0.marks.approved, $0.clock) = ("Approved", .init(before: "", after: "", base: 0, from: 3000)) }
        let words = try Self.left(block, .muted), wanted = Self.right - Self.width("00s") - 8 - Self.width("Approved")
        #expect(Self.near(words, wanted), "\(words) of \(wanted)")
    }

    /// The address of the page a command serves is a button on its line: it alone takes the press, underlined under the pointer, and
    /// the line's words light with it.
    @Test func theAddressOpensThePageAndNotTheLine() throws {
        let serves: (inout MacAgentPanePageRow) -> Void = {
            ($0.marks.page, $0.marks.opens) = ("localhost:5173", "Open http://localhost:5173/")
            $0.clock = .init(before: "", after: "", base: 0)
        }
        let (block, top) = try Self.line("Watered beds", serves)
        let left = Self.right - Self.width("00s") - 16 - 18 - Self.width("localhost:5173")
        let globe = try #require(block.icons.first { $0.color == MacColor.accent.index }).rect
        #expect(Self.near(globe.minX, left) && globe.minY == top + 9 && globe.size == CGSize(width: 14, height: 14), "\(globe) from \(left)")
        #expect(Self.near(try Self.left(block, .accent), left + 18))
        let address = CGPoint(x: left + 40, y: top + 16), index = try #require(block.controlIndex(at: address))
        #expect(block.controls[index].action == "press:page" && block.controls[index].label == "Open http://localhost:5173/")
        #expect(block.controlIndex(at: CGPoint(x: left - 4, y: top + 16)).map { block.controls[$0].action } == "toggle")
        let words = CGPoint(x: try #require(block.lines.first).origin.x + 4, y: top + 16)
        #expect(block.hoverInk(at: words, hovered: index) == MacColor.text.index && block.hoverInk(at: address, hovered: index) == nil)
        let under = try #require(block.rects.first { $0.color == MacColor.accent.index })
        #expect(under.rect.height == 1 && under.pointed?.on == .control(index) && under.pointed?.shows == true)
    }

    /// A long address is cut at 24 figures with its globe, and a long line ends before it.
    @Test func aLongAddressAndALongLineAreCut() throws {
        let long = String(repeating: "water the north bed ", count: 12)
        let (block, _) = try Self.line(long) { $0.marks.page = "localhost:3000/garden/plans/for/the/north/beds" }
        let most = 24 * Self.width("0"), chip = try #require(block.controls.last { $0.action == "press:page" }).rect
        #expect(chip.width <= most && chip.width > most - 12, "\(chip.width) of \(most)")
        let chevron = try #require(block.icons.first { MacPackIcon(atlasName: $0.name)?.name == "disclosure.collapsed" }).rect
        #expect(chevron.maxX < chip.minX - 7.9 && chevron.maxX > chip.minX - 40, "\(chevron) by \(chip)")
    }
}
#endif
