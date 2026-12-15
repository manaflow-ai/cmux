import CoreGraphics
import Foundation

/// A sideways swipe on the page itself moves to the tab beside it, as a paging scroll view turns
/// its pages (Aziz, 2026-12-05: "rex terminal on ios lets me move between pages via horizontal
/// paging gestures. not just via the top toolbar drags"). The page follows the finger 1:1, a
/// release past half the page or a fling toward a neighbour turns it, anything less springs back,
/// and past the first or the last tab the page rubber-bands, as a scroll view at its end does.
///
/// Who owns a touch (design/gesture-matrix.md, "The rule"): the innermost view that can use the
/// drag keeps it. The page swipe starts only where nothing else wants a sideways drag:
/// - not from the leading edge strip, where the back swipe starts (`EdgeBackSwipe`);
/// - not on the top bar (the strip's own drag pages there) or text being edited;
/// - not on a scroll view that can still scroll that way (a code block, a table, the key row):
///   it gets the drag, and the page swipe only once it is at that edge;
/// - not after the finger was held still first (a press: text selection, a menu, a lift);
/// - not where the client keeps sideways drags (`TabsDataSource.allowsContentPaging`: a web page,
///   a streamed screen, the terminal's key row and joystick).
///
/// The tabs are the strip's (every pane's, in its order), without the New Tab chip: a swipe on the
/// page never makes a tab or opens the chip's menu; past the last tab it rubber-bands.
enum ContentPaging {
    /// Points per second past which a release turns the page toward the fling, whatever the
    /// distance (UIKit's paging scroll view turns on a short flick too).
    static let flingVelocity: CGFloat = 300
    /// The share of the page a slow release must have crossed to turn it.
    static let commitFraction: CGFloat = 0.5
    /// A finger held still this long before the drag began was a press (text selection, a
    /// context menu, a long press lifting a row), not a swipe. The terminal's selection starts at
    /// 0.45 s and the chat's lift at 0.15 s; a swipe begins moving at once.
    static let pressHold: TimeInterval = 0.35
    /// How far past the first or the last tab the page goes for a drag: UIScrollView's rubber band
    /// (0.55 of the finger's travel, never more than the page's width).
    static let bandCoefficient: CGFloat = 0.55
    /// The leading edge the back swipe owns when the client names none (UIKit's own edge pan's).
    static let defaultEdgeReserve: CGFloat = 20

    // MARK: Which tab

    /// The tab a drag of `translation` (points; negative = the finger moving toward the leading
    /// edge, which brings the next tab in) heads to: the one after `index` or before it, nil past
    /// either end or when the finger has not moved.
    static func neighbour(of index: Int, count: Int, translation: CGFloat) -> Int? {
        guard count > 0, translation != 0, (0..<count).contains(index) else { return nil }
        let next = translation < 0 ? index + 1 : index - 1
        return (0..<count).contains(next) ? next : nil
    }

    // MARK: Following the finger

    /// The page's offset for a drag of `translation` on tab `index` of `count`: 1:1 toward a
    /// neighbour, never past it, and rubber-banded where there is none (past the first or the
    /// last tab).
    static func offset(translation: CGFloat, index: Int, count: Int, width: CGFloat) -> CGFloat {
        guard width > 0, translation != 0 else { return 0 }
        guard neighbour(of: index, count: count, translation: translation) != nil else {
            let band = rubberBand(abs(translation), dimension: width)
            return translation < 0 ? -band : band
        }
        return min(width, max(-width, translation))
    }

    /// UIScrollView's rubber band: `(1 - 1 / (x * c / d + 1)) * d`, close to `c * x` for a short
    /// pull and never reaching `d`.
    static func rubberBand(_ distance: CGFloat, dimension: CGFloat, coefficient: CGFloat = bandCoefficient) -> CGFloat {
        guard distance > 0, dimension > 0 else { return 0 }
        return (1 - 1 / (distance * coefficient / dimension + 1)) * dimension
    }

    /// The fractional page the row shows when the page sits `offset` from tab `index`: the strip
    /// follows the page by it (`PagedTabStrip.follow`).
    static func position(index: Int, offset: CGFloat, width: CGFloat) -> CGFloat {
        CGFloat(index) - offset / max(1, width)
    }

    // MARK: Release

    /// The tab the page settles on when the finger lifts with the page `offset` from tab `index`
    /// and the finger moving at `velocity` (points per second, negative toward the leading edge):
    /// a fling toward a neighbour turns to it; a slow release turns once the page crossed half
    /// way, unless the finger is flinging back; otherwise it springs back. One page at most.
    static func target(index: Int, count: Int, offset: CGFloat, velocity: CGFloat, width: CGFloat) -> Int {
        guard count > 0, (0..<count).contains(index), width > 0 else { return max(0, min(index, count - 1)) }
        // Toward which neighbour the page is out (the finger's direction when it is still on it).
        let direction = offset != 0 ? offset : velocity
        guard let neighbour = neighbour(of: index, count: count, translation: direction) else { return index }
        let towardNeighbour = (velocity < 0) == (direction < 0)
        if abs(velocity) >= flingVelocity { return towardNeighbour && offset != 0 ? neighbour : index }
        return abs(offset) >= width * commitFraction ? neighbour : index
    }

    /// The release spring's start speed as SwiftUI's unit velocity (the share of the remaining
    /// travel per second): the page leaves the finger at the finger's speed. 0 when there is no
    /// travel left or the finger moves away from where the page goes; capped so a wild flick does
    /// not throw the page past it.
    static func unitVelocity(velocity: CGFloat, from offset: CGFloat, to target: CGFloat, cap: CGFloat = 12) -> Double {
        let remaining = target - offset
        guard abs(remaining) > 0.5 else { return 0 }
        let unit = velocity / remaining
        return Double(min(cap, max(0, unit)))
    }

    // MARK: Who owns the touch

    /// A drag that is more sideways than up or down (as UIKit's scroll views decide which axis a
    /// drag is).
    static func isSideways(dx: CGFloat, dy: CGFloat) -> Bool {
        dx != 0 && abs(dx) > abs(dy)
    }

    /// The finger went down in the leading edge strip `reserve` wide, the back swipe's.
    static func inLeadingEdge(x: CGFloat, width: CGFloat, rightToLeft: Bool, reserve: CGFloat = defaultEdgeReserve) -> Bool {
        (rightToLeft ? width - x : x) <= reserve
    }

    /// The finger went down on the bar, `barInset` deep from its edge (the top bar with the strip,
    /// or a bottom bar), whose own drags page the strip or open the grid.
    static func onBar(y: CGFloat, height: CGFloat, barInset: CGFloat, barAtTop: Bool) -> Bool {
        barAtTop ? y < barInset : y > height - barInset
    }

    /// A press, not a swipe: the finger stayed down `held` seconds before the drag began.
    static func wasPress(held: TimeInterval) -> Bool { held > pressHold }

    /// A horizontal scroll view at content offset `offset` (between `minOffset` and `maxOffset`)
    /// keeps a drag of `translation`: it overflows and can still scroll that way (the finger
    /// moving toward the leading edge scrolls to larger offsets). At that edge, or when it fits,
    /// the page swipe takes the drag.
    static func scrollerKeeps(offset: CGFloat, minOffset: CGFloat, maxOffset: CGFloat, translation: CGFloat) -> Bool {
        guard maxOffset > minOffset + 0.5, translation != 0 else { return false }
        return translation < 0 ? offset < maxOffset - 0.5 : offset > minOffset + 0.5
    }

    // MARK: VoiceOver

    /// The tab a VoiceOver three-finger swipe goes to: toward the edge it scrolls to (a swipe left
    /// scrolls to the trailing content, the next tab), nil past either end or for up and down.
    static func accessibilityTarget(trailing: Bool?, index: Int, count: Int) -> Int? {
        guard let trailing else { return nil }
        return neighbour(of: index, count: count, translation: trailing ? -1 : 1)
    }
}
