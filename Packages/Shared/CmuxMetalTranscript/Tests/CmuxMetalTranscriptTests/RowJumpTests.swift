#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// Jumps to a prompt (the page's rail beside the transcript, Previous and Next Turn), a mouse's wheel, and the place the page's own
/// transcript follows. The page moved its hidden one alone: with Metal only none of its rail was there, and each notch of a wheel
/// went 16 px at once where the page's goes 40 over a glide.
@MainActor @Suite("Jumps to a row")
struct RowJumpTests {
    private static let reply = (1...9).map { "Shelf \($0) holds one jar of beans and a jar of peas." }.joined(separator: "\n\n")

    /// `count` turns, `p1` the first prompt and `r1` its reply.
    private func chat(_ count: Int = 40) throws -> PaneHost {
        try PaneHost(items: (1...count).flatMap { turn in
            [TranscriptItem(id: "p\(turn)", role: .user, kind: .text, string: "What is on shelf \(turn)?"),
             TranscriptItem(id: "r\(turn)", role: .assistant, kind: .text, string: Self.reply)]
        })
    }

    private func item(_ id: String, _ host: PaneHost) throws -> Int { try #require(host.document.items.firstIndex { $0.id == id }) }

    /// How far under the view's top item `id` begins.
    private func under(_ id: String, _ host: PaneHost) throws -> Double {
        try host.document.head(ofItem: item(id, host)) - host.view.surface.viewport.offset
    }

    /// A jump over rows that only had estimated heights is where it goes at once, and stays there as they are laid out. The view
    /// follows the chat's end no longer, even with that prompt the last.
    @Test(arguments: ["p3", "p20", "p40"]) func aJumpLandsWhereItGoes(_ id: String) throws {
        let host = try chat(), viewport = host.view.surface.viewport
        host.view.show(item: try item(id, host), under: 35, ride: nil, flash: false)
        let landed = try under(id, host), most = id == "p40" ? 600.0 : 35.5
        #expect(landed > 34.5 && landed < most && !viewport.followsBottom)
        _ = viewport.frame()
        for block in 0..<viewport.document.firstBlock(ofItem: try item(id, host)) { _ = host.document.laidBlock(block) }
        _ = viewport.frame()
        let after = try under(id, host)
        #expect(abs(after - landed) < 0.5 && !viewport.followsBottom)
    }

    /// A step rides 180 ms to a prompt no more than a view away, a bookmark's jump at least 200; one farther is there at once.
    @Test func onlyANearRowIsRiddenTo() throws {
        let host = try chat(), viewport = host.view.surface.viewport, now = ProcessInfo.processInfo.systemUptime
        viewport.show(item: try item("p20", host), under: 35, now: now)
        #expect(!viewport.isJumping)
        for (ride, seconds) in [(RowRide.step, 0.18), (.jump, 0.2)] {
            let from = viewport.offset, next = try item(ride == .step ? "p21" : "p22", host)
            viewport.show(item: next, under: 35, ride: ride, now: now)
            #expect(viewport.isJumping && viewport.offset == from)
            viewport.ride(now: now + seconds - 0.03)
            #expect(viewport.isJumping && viewport.offset > from)
            viewport.ride(now: now + 0.5)
            let landed = host.document.head(ofItem: next) - viewport.offset
            #expect(abs(landed - 35) < 0.5 && !viewport.isJumping && !viewport.followsBottom)
        }
        viewport.show(item: try item("p2", host), under: 35, ride: .step, now: now)
        let far = try under("p2", host)
        #expect(abs(far - 35) < 0.5 && !viewport.isJumping)
    }

    /// The reader's own scroll ends the ride where it is.
    @Test func aScrollEndsTheRide() throws {
        let host = try chat(), viewport = host.view.surface.viewport, now = ProcessInfo.processInfo.systemUptime
        viewport.show(item: try item("p20", host), under: 35, now: now)
        viewport.show(item: try item("p21", host), under: 35, ride: .step, now: now)
        viewport.ride(now: now + 0.05)
        let here = viewport.offset
        host.view.scroll(by: 12, notch: false)
        viewport.ride(now: now + 1)
        #expect(viewport.offset == here + 12)
    }

    private func turn(_ lines: Int32, _ host: PaneHost) throws -> Double {
        let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0))
        let wheel = try #require(NSEvent(cgEvent: event))
        #expect(!wheel.hasPreciseScrollingDeltas)
        host.view.scrollWheel(with: wheel)
        return -Double(wheel.scrollingDeltaY) * 40
    }

    /// A mouse's wheel goes 40 px a line, as a page's, eased; the next notch adds what the last still has to go. A trackpad's own
    /// distance is where the view goes at once.
    @Test func aNotchOfAWheelIsEased() throws {
        let host = try chat(), viewport = host.view.surface.viewport, still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        viewport.setOffset(4_000, byReader: true)
        let one = try turn(1, host)
        #expect(one < 0 && viewport.isJumping == !still)
        let two = try turn(2, host)
        host.settle()
        #expect(abs(viewport.offset - (4_000 + one + two)) < 0.01)

        let now = ProcessInfo.processInfo.systemUptime
        viewport.setOffset(4_000, byReader: true)
        viewport.notch(by: 40, still: false, now: now)
        viewport.ride(now: now + 0.06)
        let part = viewport.offset
        // Half the way in under a third of the time.
        #expect(part > 4_020 && part < 4_040)
        viewport.notch(by: 40, still: false, now: now + 0.06)
        viewport.ride(now: now + 0.3)
        #expect(abs(viewport.offset - 4_080) < 0.01 && !viewport.isJumping)
        viewport.notch(by: 40, still: true, now: now)
        #expect(abs(viewport.offset - 4_120) < 0.01)
        // Down to the chat's end, the view follows it again.
        viewport.setOffset(viewport.maxOffset - 30, byReader: true)
        viewport.notch(by: 40, still: false, now: now)
        #expect(!viewport.followsBottom)
        viewport.ride(now: now + 0.3)
        #expect(viewport.isAtBottom && viewport.followsBottom)
    }

    /// The place is the first row that begins in view, over the view's top by what is left of the one before; in a row longer than
    /// the view, that one. Rows of one row of the page are its.
    @Test func thePlaceIsTheFirstRowThatBeginsInView() throws {
        let long = (1...60).map { "Shelf \($0) holds one jar." }.joined(separator: "\n\n")
        var items = [TranscriptItem(id: "p1", role: .user, kind: .text, string: "And now?")]
        items += (1...3).map { TranscriptItem(id: "run-\($0)", role: .assistant, kind: .text, string: "Jar \($0).") }
        items += [TranscriptItem(id: "long", role: .assistant, kind: .text, string: long), TranscriptItem(id: "p2", role: .user, kind: .text, string: "And then?")]
        let host = try PaneHost(items: items), viewport = host.view.surface.viewport
        func place(at offset: Double) throws -> RowPlace {
            viewport.setOffset(offset, byReader: true)
            _ = viewport.frame()
            return try #require(viewport.place { $0.hasPrefix("run-") ? "run" : $0 == "p2" ? nil : $0 })
        }
        let top = try place(at: 0)
        #expect(top == RowPlace(row: "p1", within: 0))
        let run = host.document.head(ofItem: 1), text = host.document.head(ofItem: 4)
        // A little over the run, and inside its first line: the run began above, what follows it begins in view.
        let over = try place(at: run - 5), inside = try place(at: run + 5), deep = try place(at: text + 700)
        #expect(over.row == "run" && abs(over.within - 27) < 0.01)
        #expect(inside.row == "long" && abs(inside.within - (run + 5 + 32 - text)) < 0.01)
        #expect(deep.row == "long" && abs(deep.within - 732) < 0.01)
    }

    /// The prompt a jump lands on is lit for a moment: the text's colour lies over its bubble's, 22 % of it in all at first and the
    /// bubble's own 12 % at the end; no other bubble, and no ink of its words.
    @Test func aJumpLightsItsPrompt() throws {
        let host = try chat(), surface = host.view.surface, now = ProcessInfo.processInfo.systemUptime
        surface.show(item: try item("p20", host), under: 35, ride: nil, flash: true, now: now)
        let text = surface.renderer.color(MacColor.text.index), bubble = surface.renderer.color(MacColor.bubble.index)
        func washes(at time: Double) throws -> [Float] {
            var overlay = TranscriptRenderer.Overlay()
            overlay.lit = surface.lit(time)
            surface.renderer.build(surface.viewport.frame().blocks, document: host.document, overlay: overlay, scale: 1, width: 800)
            let rects = surface.renderer.instances.filter { $0.kind & 0xFF == 2 }
            let bubbles = rects.filter { $0.color == bubble }, over = rects.filter { $0.color.w < 1 && $0.color.x == text.x }
            #expect(!bubbles.isEmpty)
            for wash in over { #expect(bubbles.contains { $0.origin == wash.origin && $0.size == wash.size && $0.radius == wash.radius }) }
            return over.map(\.color.w)
        }
        let first = try washes(at: now), later = try washes(at: now + 0.7), over = try washes(at: now + 1.5)
        #expect(first.count == 1 && later.count == 1 && over.isEmpty)
        let lit = Double(first.first ?? 0)
        #expect(abs(0.88 * (1 - lit) - 0.78) < 0.001)
        #expect((later.first ?? 1) < (first.first ?? 0) && surface.landing == nil)
        // A jump that lights nothing puts the last one's light out.
        surface.show(item: try item("p21", host), under: 35, ride: nil, flash: true, now: now)
        surface.show(item: try item("p22", host), under: 35, ride: .step, flash: false, now: now)
        #expect(surface.lit(now) == nil)
        // One that lands on a line over its bubble lights the bubble.
        surface.show(item: try item("p21", host), under: 35, ride: nil, flash: true, lights: try item("p22", host), now: now)
        #expect(surface.lit(now)?.blocks == host.document.itemRange(ofItem: try item("p22", host)))
    }
}
#endif
