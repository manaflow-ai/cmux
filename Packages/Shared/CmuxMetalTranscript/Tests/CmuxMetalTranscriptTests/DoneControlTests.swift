#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import QuartzCore
import Testing

/// A Copy that went through (webviews `CopyButton.tsx`): the page's button has a check for 1.2 s and says "Copied"; Metal's did nothing,
/// so nothing said whether the words were on the clipboard.
@MainActor @Suite("Copied")
struct DoneControlTests {
    /// The time the chat reads, which a test moves on.
    private final class Clock { var now = 1_760_000_000_000.0 }

    private func pane(_ items: [TranscriptItem], _ clock: Clock) throws -> PaneHost {
        let host = try PaneHost(items: items)
        host.document.clock = { clock.now }
        host.view.surface.renderer.atlas.reset(scale: 1)
        // The app draws the pack's icons; here each is a white square, and its name tells which.
        host.view.surface.renderer.atlas.iconSource = { _, size, scale in
            let context = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            return context?.makeImage()
        }
        return host
    }

    private struct Icon { var name: String, color: SIMD4<Float> }

    /// The icons a frame draws.
    private func icons(_ host: PaneHost) throws -> [Icon] {
        let surface = host.view.surface, renderer = surface.renderer, visible = surface.viewport.frame().blocks
        var overlay = TranscriptRenderer.Overlay(control: surface.hoveredControl)
        overlay.rows = surface.reveal.inks(.greatestFiniteMagnitude, cards: false, host.document.blocks(of:))
        overlay.cards = surface.reveal.inks(.greatestFiniteMagnitude, cards: true, host.document.blocks(of:))
        if surface.viewport.isAnyDone { overlay.isDone = { surface.viewport.done($0, of: $1) != nil } }
        renderer.build(visible, document: host.document, overlay: overlay, scale: 1, width: 800)
        let names = ["action.copy", "action.confirm", "action.fork"].map(MacAgentPaneMarks.icon)
        return try renderer.instances.filter { $0.kind & 0xFF == 4 }.map { quad in
            let size = CGSize(width: Int(quad.size.x), height: Int(quad.size.y))
            let name = names.first { name in
                guard let entry = renderer.atlas.icon(named: name, size: size) else { return false }
                return Float(entry.x) == quad.uv.x && Float(entry.y) == quad.uv.y
            }
            return Icon(name: try #require(name), color: quad.color)
        }
    }

    private func button(_ host: PaneHost, _ action: String) throws -> CGPoint {
        for block in host.view.surface.viewport.frame().blocks {
            guard let control = block.block.controls.first(where: { $0.action == action }) else { continue }
            let box = control.plate ?? control.rect
            return CGPoint(x: box.midX, y: box.midY + CGFloat(block.y))
        }
        throw CocoaError(.featureUnsupported)
    }

    private func names(_ host: PaneHost) -> [String?] {
        host.view.surface.needsDraw = true
        host.view.surface.drawIfNeeded(layer: CAMetalLayer(), showsIndicator: false)
        return (host.view.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }.filter { $0.accessibilityRole() == .button }.map { $0.accessibilityLabel() }
    }

    /// Only the button that did it, for 1.2 s; the view draws again when that is over. Its tooltip and VoiceOver say so too.
    @Test func itHasACheckForAMoment() throws {
        let clock = Clock(), copy = MacAgentPaneMarks.icon("action.copy"), check = MacAgentPaneMarks.icon("action.confirm"), fork = MacAgentPaneMarks.icon("action.fork")
        var ask = TranscriptItem(id: "ask", role: .user, kind: .text, string: "Water the north bed first, please.")
        ask.offer = RowOffer([.init(id: "copy", icon: "action.copy", label: "Copy"), .init(id: "fork", icon: "action.fork", label: "Fork from here")], place: .under(2))
        let host = try pane([ask], clock), at = try button(host, "copy"), surface = host.view.surface
        surface.hover(at: at, now: 0)
        #expect(try icons(host).map(\.name) == [copy, fork])
        host.view.did("copy", ofItem: "ask")
        #expect(try icons(host).map(\.name) == [check, fork])
        #expect(names(host) == ["Copied", "Fork from here"])
        #expect(surface.viewport.nextChange == clock.now + 1200)
        surface.tips.point(at: at, now: 0)
        surface.tips.frame(surface.viewport.frame().blocks, width: 800, now: 1)
        let copied = try #require(surface.tips.shown?.frame.width)
        clock.now += 1200
        surface.tips.frame(surface.viewport.frame().blocks, width: 800, now: 2)
        let named = try #require(surface.tips.shown?.frame.width)
        #expect(copied > named)
        #expect(try icons(host).map(\.name) == [copy, fork])
        #expect(names(host) == ["Copy", "Fork from here"] && surface.viewport.nextChange == nil)
    }

    /// An opened message's corner Copy (`CardCopy.css`) is at 45 % until the pointer is on its card, lit under it, and in the words' colour
    /// once it is done, wherever the pointer is.
    @Test func aMessagesCopyIsFaintUntilThePointerIsOnItsCard() throws {
        let clock = Clock(), words = String(repeating: "The south bed needs shade by noon. ", count: 8)
        let host = try pane([TranscriptItem(id: "m", role: .assistant, kind: .text, title: MacAgentPaneMarks.message, string: words + "\n\n" + words)], clock)
        let surface = host.view.surface, last = try #require(surface.viewport.frame().blocks.last)
        func ink() throws -> SIMD4<Float> { try #require(try icons(host).first?.color) }
        let muted = surface.renderer.color(MacColor.muted.index), text = surface.renderer.color(MacColor.text.index)
        let rests = try ink()
        #expect(abs(rests.w - 0.45 * muted.w) < 0.001)
        // Its second paragraph is in the card as well.
        let inside = CGPoint(x: 400, y: CGFloat(last.y) + 10)
        surface.hover(at: inside, now: 0)
        #expect(try ink() == muted)
        let button = try button(host, "copy-message")
        surface.hoveredControl = surface.viewport.control(at: button)
        #expect(try ink() == text)
        surface.hoveredControl = nil
        surface.hover(at: nil, now: 1)
        surface.reveal = HoverReveal()
        host.view.did("copy-message", ofItem: "m")
        #expect(try ink() == text)
    }
}
#endif
