import CmuxMetalTranscriptCore
import Foundation
import QuartzCore

/// A prompt the reader jumped to: its bubble is lit for a moment, then eases back (webviews scrollMotion.ts `highlightBubble`).
struct Landing {
    var item: String
    var began: Double
    /// `HIGHLIGHT_MS`.
    static let seconds = 1.4
    /// The text's share of the bubble's colour, lit and at rest (`--acpmux-landing-highlight`, `.cv-user__bubble`).
    static let lit = 0.22, rests = 0.12

    /// How much of the text's colour goes over the bubble's own at `now`; nil: it is over.
    func ink(at now: Double) -> Float? {
        guard now < began + Self.seconds else { return nil }
        // Its first keyframe holds for 35 % of the eased way.
        let way = max(0, HoverReveal.eased((now - began) / Self.seconds, 0.23, 1, 0.32, 1) - 0.35) / 0.65
        let share = Self.lit + (Self.rests - Self.lit) * way
        return Float(1 - (1 - share) / (1 - Self.rests))
    }
}

extension TranscriptSurface {
    /// ``TranscriptViewport/show(item:under:ride:now:)``. `flash`: its bubble lights up, or that of item `lights`, when
    /// the row it begins has more over its bubble.
    func show(item: Int, under: Double, ride: RowRide?, flash: Bool, lights: Int? = nil, now: Double = CACurrentMediaTime()) {
        guard document.items.indices.contains(item), document.items.indices.contains(lights ?? item) else { return }
        landing = flash ? Landing(item: document.items[lights ?? item].id, began: now) : nil
        viewport.show(item: item, under: under, ride: ride)
        needsDraw = true
    }

    /// ``TranscriptViewport/notch(by:still:now:)``.
    func scroll(byNotch delta: Double, still: Bool) {
        guard delta != 0 else { return }
        viewport.notch(by: delta, still: still)
        lastScroll = CACurrentMediaTime()
        needsDraw = true
    }

    /// The blocks of the prompt that is lit, and how much; forgets one that is over.
    func lit(_ now: Double) -> (blocks: Range<Int>, ink: Float)? {
        guard let landing else { return nil }
        guard let ink = landing.ink(at: now), let item = document.items.firstIndex(where: { $0.id == landing.item }) else {
            self.landing = nil
            return nil
        }
        return (document.itemRange(ofItem: item), ink)
    }
}
