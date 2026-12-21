import CoreGraphics
import Foundation

/// Where every part of the zooming page is drawn at one moment: the clip (the rect, its corners),
/// the page inside it (scale and origin), the card shadow under it, the card's close button at
/// its corner and the screen's edge fade over it. One value for a frame of a flight, a frame of a
/// pinch and the settled page or card, so the render server's key frames (`PageStage`) and the
/// settled placement are the same numbers, made by the same function (`PageFrameGeometry`).
///
/// Every rect is in the page stage's coordinates: the screen's, except on the settled grid, where
/// it is the grid's content (`followsGrid`) and the stage moves it with the grid's scroll.
struct PageFrame: Equatable, Sendable {
    /// The clip: the zooming rect.
    var rect: CGRect
    /// Its trailing and leading corners (`ZoomPresentation.radius`, `leadingRadius`).
    var radius: CGFloat
    var leadingRadius: CGFloat
    /// The full-size page drawn into `rect`: scaled about its top-leading corner by `scale`, its
    /// top-leading corner at `pageOrigin` from the rect's (left of and above it as the card shows
    /// a band of the page).
    var scale: CGFloat
    var pageOrigin: CGPoint
    /// The grid cards' shadow under the rect, as a fraction of theirs.
    var shadow: Double
    /// The card's close button over the rect's top-trailing corner, its distance in from the
    /// corner's edges, and its opacity (0: not drawn by the stage).
    var closeInset: CGFloat
    var closeOpacity: Double
    /// The screen's top and bottom fade over the page (`OverviewLayout.pageFadeStops`): the alpha
    /// at each of `fadeLocations`.
    var fadeAlphas: [CGFloat]
    /// Live pages beside the page draw outside the rect (the paged strip's settled page): the
    /// clip widens by this much each side and has no corners.
    var spread: CGFloat = 0
    /// `rect` is in the grid's content coordinates (the settled grid).
    var followsGrid = false

    /// The close button's frame in the stage, `size` points square.
    func closeFrame(size: CGFloat) -> CGRect {
        CGRect(x: rect.maxX - closeInset - size, y: rect.minY + closeInset, width: size, height: size)
    }
}

/// What the zooming page's frames are made of, fixed for one flight: the grid's layout, the
/// page's end on the screen, the card's end, and the transition's taste. `TabsScreen` builds it
/// from its state (`TabsScreen.pageFrameGeometry`); `frame(...)` is `placedPage`'s arithmetic.
struct PageFrameGeometry: Equatable, Sendable {
    var layout: OverviewLayout
    /// The page's end: what is seen of the page, full screen (`OverviewLayout.seenRect`).
    var full: CGRect
    /// The card's end on the screen at the grid's resting scale.
    var card: CGRect
    /// The card end grows with the grid's settle scale (`OverviewLayout.zoomScaled`): a grid card.
    /// A new tab's centred rect does not.
    var cardScalesWithGrid: Bool
    var screenRadius: CGFloat
    var cardRadius: CGFloat
    /// The page's leading corners full screen where they are not the screen's (a column covers
    /// the page's leading inset: square there).
    var leadingScreenRadius: CGFloat?
    var variant: TabTransitionVariant
    /// The page's content offset the card shows (`TabsDataSource.zoomContentOffset`), reached on
    /// the card (`OverviewLayout.cardAnchorFraction`).
    var cardContentOffset: CGFloat
    /// The close button's size (`TabsKitMetrics.cardClose`) and whether the zoom draws it (not for
    /// a new tab growing from the screen's centre, nor in Select Tabs).
    var closeSize: CGFloat
    var drawsClose: Bool

    /// The edge fade's stop locations (constant for a layout).
    var fadeLocations: [CGFloat] { layout.pageFadeStops(shown: 0).map(\.location) }

    /// The page at `progress` (0 the page, 1 the card) with the pinch's free `offset`.
    /// `headingToOverview`: the card's close button fades in only toward the grid.
    func frame(progress p: Double, offset: CGVector = .zero, headingToOverview: Bool) -> PageFrame {
        let shown = min(1, max(0, p))
        let end = cardScalesWithGrid ? layout.zoomScaled(card, shown: shown, variant: variant) : card
        let g = ZoomPresentation.make(phase: .animating, progress: p, offset: offset, full: full, card: end, gridOrigin: .zero,
                                      screenRadius: screenRadius, cardRadius: cardRadius, settledPageRadius: 0,
                                      leadingScreenRadius: leadingScreenRadius, variant: variant)
        return placed(g, span: layout.pageSpan(forWidth: g.rect.width), shown: shown,
                      closeOpacity: drawsClose ? CardChrome.zoomCloseOpacity(progress: p, headingToOverview: headingToOverview) : 0)
    }

    /// The settled page: full screen, square (or the screen's corner during a toolbar swipe).
    func pageFrame(size: CGSize, radius: CGFloat, offsetX: CGFloat, spread: CGFloat) -> PageFrame {
        let g = ZoomPresentation(rect: CGRect(origin: CGPoint(x: offsetX, y: 0), size: size), radius: radius, leadingRadius: radius,
                                 shadow: 0, followsGrid: false)
        var f = placed(g, span: (minX: 0, width: size.width), shown: 0, closeOpacity: 0)
        f.spread = spread
        return f
    }

    /// The settled card, in the grid's content coordinates (`rect`): the stage moves it with the
    /// grid's scroll. Its close button is the grid's (a control), not the stage's.
    func cardFrame(_ rect: CGRect) -> PageFrame {
        let g = ZoomPresentation(rect: rect, radius: cardRadius, leadingRadius: cardRadius, shadow: 1, followsGrid: true)
        var f = placed(g, span: layout.pageSpan(forWidth: rect.width), shown: 1, closeOpacity: 0)
        f.followsGrid = true
        return f
    }

    private func placed(_ g: ZoomPresentation, span: (minX: CGFloat, width: CGFloat), shown: Double, closeOpacity: Double) -> PageFrame {
        let scale = span.width > 0 ? max(0.01, g.rect.width / span.width) : 1
        let anchor = layout.cardAnchorFraction(g.rect.width)
        let contentOffset = anchor > 0 ? anchor * cardContentOffset : 0
        return PageFrame(rect: g.rect, radius: g.radius, leadingRadius: g.leadingRadius, scale: scale,
                         pageOrigin: CGPoint(x: -span.minX * scale, y: -contentOffset * scale), shadow: g.shadow,
                         closeInset: layout.closeInset(radius: g.radius, close: closeSize), closeOpacity: closeOpacity,
                         fadeAlphas: layout.pageFadeStops(shown: shown).map(\.alpha))
    }

    /// The same geometry aimed at another card end (the grid changed under a flight: a tab came or
    /// went, the layout moved).
    func retargeted(card: CGRect) -> PageFrameGeometry {
        var g = self
        g.card = card
        return g
    }
}

/// A flight's frames for the render server: the moments it shows (`times`, seconds from the
/// trajectory's start) and the page at each. When the grid moved under a running flight
/// (`blending`), the card end moves from the old one to the new one over what is left of the
/// flight, so the frame at the change is the frame that was on screen.
struct PageFlightFrames: Equatable, Sendable {
    var times: [Double]
    var frames: [PageFrame]

    /// A card end that changed mid-flight: from `from` at `start` (trajectory seconds) to the
    /// geometry's own card at the flight's end, eased.
    struct Blend: Equatable, Sendable {
        var from: CGRect
        var start: Double

        /// How far toward the new card end at trajectory time `t` of a flight ending at `end`.
        func weight(at t: Double, end: Double) -> CGFloat {
            guard end > start else { return 1 }
            let u = min(1, max(0, (t - start) / (end - start)))
            return CGFloat(u * u * (3 - 2 * u))
        }

        /// The card end at `t`, easing from `from` to `to`.
        func card(at t: Double, to: CGRect, end: Double) -> CGRect {
            let w = weight(at: t, end: end)
            return CGRect(x: from.minX + (to.minX - from.minX) * w, y: from.minY + (to.minY - from.minY) * w,
                          width: from.width + (to.width - from.width) * w, height: from.height + (to.height - from.height) * w)
        }
    }

    init(trajectory: ZoomTrajectory, geometry: PageFrameGeometry, from: Double = 0, blend: Blend? = nil) {
        let heading = trajectory.start.headingToOverview
        let duration = trajectory.duration
        times = trajectory.keyTimes(from: from)
        frames = times.map { t in
            let s = trajectory.sample(at: t)
            var g = geometry
            if let blend { g.card = blend.card(at: t, to: geometry.card, end: duration) }
            return g.frame(progress: s.progress, offset: s.offset, headingToOverview: heading)
        }
    }

    /// The trajectory time after which the page's rect moves less than `tolerance` points from where
    /// it ends (a spring's tail the display no longer shows): the end of the motion a screen
    /// recording of the flight sees.
    func motionEnd(tolerance: CGFloat = 1.0 / 3) -> Double {
        guard let last = frames.last else { return times.last ?? 0 }
        let end = last.rect
        for i in frames.indices.reversed() {
            let r = frames[i].rect
            if abs(r.minX - end.minX) > tolerance || abs(r.minY - end.minY) > tolerance
                || abs(r.maxX - end.maxX) > tolerance || abs(r.maxY - end.maxY) > tolerance {
                return times[min(i + 1, times.count - 1)]
            }
        }
        return times.first ?? 0
    }

    /// Key times for Core Animation: each moment's fraction of the span from the first to the last.
    var keyTimes: [Double] {
        guard let first = times.first, let last = times.last, last > first else { return times.map { _ in 0 } }
        return times.map { ($0 - first) / (last - first) }
    }

    var span: Double { (times.last ?? 0) - (times.first ?? 0) }
}
