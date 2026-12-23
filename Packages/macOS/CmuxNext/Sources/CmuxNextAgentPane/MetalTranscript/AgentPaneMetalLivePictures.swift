import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// Pictures of the page's own cards (``AgentPaneMetalPageLive``), cut out of a picture of the page, for Metal to draw while the
/// transcript moves. A card taller than the view is pictured part by part, as the reader comes to them.
@MainActor
final class AgentPaneMetalLivePictures {
    struct Kept {
        var image: CGImage
        /// The card's size, in the transcript's points.
        var size: CGSize
    }

    /// The last ones, the newest at the end: Metal lets go of far ones and asks for them again.
    private(set) var kept: [(id: String, picture: Kept)] = []
    private static let most = 8
    /// What the page looked like in them.
    private var ground: RGBA?
    /// Pictures `pane`'s page (tests: one of their own).
    var shoot: @MainActor (AgentPaneView) async -> CGImage? = { await $0.pageSnapshot()?.cgImage(forProposedRect: nil, context: nil, hints: nil) }

    /// The page has another look: pictures in the last one go.
    func wear(_ view: MetalTranscriptNSView) {
        let now = view.surface.palette.background
        guard now != ground else { return }
        if ground != nil { view.surface.dropLivePictures() }
        ground = now
        kept = []
    }

    /// Hands `view` the picture of card `id` again.
    func give(_ id: String, to view: MetalTranscriptNSView) {
        guard let picture = kept.first(where: { $0.id == id })?.picture else { return }
        // task-owner: one picture's copy for the GPU; a transcript that is gone by then takes nothing
        Task { [weak view] in
            guard let pixels = await Self.pixels(picture.image) else { return }
            view?.surface.setPicture(pixels, size: picture.size, for: RichPicture.live(id))
            view?.setNeedsRedraw()
        }
    }

    /// Pictures what shows of `cards`, which the page draws in their place while `stands`.
    func take(_ cards: [TranscriptSurface.LiveCard], _ side: AgentPaneMetalSide, _ pane: AgentPaneView, while stands: () -> Bool) async {
        let view = side.view, page = pane.page?.frame ?? pane.webView.frame, look = ground
        // Under a menu there is nothing to picture.
        let over = side.overlays(pane).map(\.rect)
        let onPage = { (rect: CGRect) in AgentPaneView.sessionInfoPageRect(pane.convert(rect, from: view), bounds: page, flipped: pane.isFlipped, zoom: 1) }
        // The page draws all of a card its box shows a part of, under the cards beside that box.
        let others = view.surface.liveCards
        let shown = cards.compactMap { card -> (card: TranscriptSurface.LiveCard, whole: CGRect, part: CGRect)? in
            let whole = view.inView(card.outer)
            var part = whole.intersection(view.bounds)
            if let shows = card.shows, others.contains(where: { $0.id != card.id && $0.rect.height > 0 && $0.outer.intersects(card.outer) }) {
                part = part.intersection(view.inView(CGRect(x: card.outer.minX, y: shows.lowerBound, width: card.outer.width, height: shows.upperBound - shows.lowerBound)))
            }
            return part.isEmpty || over.contains { $0.intersects(part) } ? nil : (card, onPage(whole), onPage(part))
        }
        guard !shown.isEmpty, page.width > 0, let image = await shoot(pane), stands(), look == ground else { return }
        let pixels = CGAffineTransform(scaleX: CGFloat(image.width) / page.width, y: CGFloat(image.width) / page.width)
        for (card, whole, part) in shown {
            let last = kept.first { $0.id == card.id && $0.picture.size == card.rect.size }?.picture.image
            // On the page's own pixels, which its card's edges are drawn on.
            let all = Self.whole(whole.applying(pixels)), here = Self.whole(part.applying(pixels))
            guard let cut = image.cropping(to: here), let made = await Self.paste(cut, at: CGPoint(x: here.minX - all.minX, y: here.minY - all.minY), in: all.size, over: last),
                  look == ground else { continue }
            kept.removeAll { $0.id == card.id }
            kept.append((card.id, Kept(image: made.image, size: card.rect.size)))
            if kept.count > Self.most { kept.removeFirst() }
            view.surface.setPicture(made.pixels, size: card.rect.size, for: RichPicture.live(card.id))
            view.setNeedsRedraw()
        }
    }

    /// `rect` with its edges on the nearest pixels, half of one going down as in a browser: over the page's top too, where the same card
    /// was a pixel taller, and what was known of it drawn a pixel off.
    private static func whole(_ rect: CGRect) -> CGRect {
        let edge = { (at: CGFloat) in (at + 0.5).rounded(.down) }, x = edge(rect.minX), y = edge(rect.minY)
        return CGRect(x: x, y: y, width: max(1, edge(rect.maxX) - x), height: max(1, edge(rect.maxY) - y))
    }

    @concurrent
    private nonisolated static func pixels(_ image: CGImage) async -> TranscriptPixels? { TranscriptPixels(image) }

    /// `part`, its top left corner at `place` in a picture `size` large, over what of that is `last` known; the rest is clear.
    @concurrent
    nonisolated static func paste(_ part: CGImage, at place: CGPoint, in size: CGSize, over last: CGImage?) async -> (image: CGImage, pixels: TranscriptPixels)? {
        let width = Int(size.width), height = Int(size.height)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .none
        if let last { context.draw(last, in: CGRect(x: 0, y: 0, width: width, height: height)) }
        context.draw(part, in: CGRect(x: place.x, y: CGFloat(height - part.height) - place.y, width: CGFloat(part.width), height: CGFloat(part.height)))
        guard let image = context.makeImage(), let pixels = TranscriptPixels(image) else { return nil }
        return (image, pixels)
    }
}
#endif
