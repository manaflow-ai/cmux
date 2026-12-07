import CoreGraphics

/// The paged strip's geometry (`TabsKitToolbarStyle.pagedTabs`): chips of their own widths in one
/// row, a page per chip. Page `i` is the scroll offset that puts chip `i`'s center on the anchor
/// (the screen's center, in the strip's own coordinates). The row is padded at both ends so the
/// first and the last chip can reach the anchor: page 0 is offset 0.
///
/// The row lists every pane's tabs (Aziz, 2026-12-03): a chip that starts another pane (`breaks`)
/// sits `groupGap` further on, with a divider in the middle of its gap. Every chip's leading edge
/// is worked out once (`starts`), so a page, the page under an offset and the chips in view cost
/// O(1) or O(log n) on a 40+ tab row, once per drag frame.
struct StripPaging: Equatable {
    var widths: [CGFloat]
    var gap: CGFloat
    /// Where a selected chip's center sits, from the strip's leading edge.
    var anchor: CGFloat
    /// The strip's visible width.
    var viewport: CGFloat
    /// The extra gap before a chip that starts another pane.
    var groupGap: CGFloat
    /// The chips that start another pane (never the first).
    var breaks: Set<Int>
    /// Each chip's leading edge in the row's coordinates.
    private(set) var starts: [CGFloat]

    init(widths: [CGFloat], gap: CGFloat, anchor: CGFloat, viewport: CGFloat, groupGap: CGFloat = 0, breaks: Set<Int> = []) {
        self.widths = widths
        self.gap = gap
        self.anchor = anchor
        self.viewport = viewport
        self.groupGap = groupGap
        self.breaks = breaks.filter { $0 > 0 && $0 < widths.count }
        var starts: [CGFloat] = []
        starts.reserveCapacity(widths.count)
        var x = max(0, anchor - (widths.first ?? 0) / 2)
        for i in widths.indices {
            if i > 0 { x += widths[i - 1] + gap + (self.breaks.contains(i) ? groupGap : 0) }
            starts.append(x)
        }
        self.starts = starts
    }

    var count: Int { widths.count }

    /// Padding before the first chip: its center lands on the anchor at offset 0.
    var leadingPad: CGFloat { max(0, anchor - (widths.first ?? 0) / 2) }
    /// Padding after the last chip: its center lands on the anchor at the end of the row.
    var trailingPad: CGFloat { max(0, viewport - anchor - (widths.last ?? 0) / 2) }

    /// Chip `i`'s center in the row's coordinates.
    func center(_ i: Int) -> CGFloat {
        guard !widths.isEmpty else { return leadingPad }
        let i = min(max(0, i), count - 1)
        return starts[i] + widths[i] / 2
    }

    /// The scroll offset of page `i`.
    func offset(_ i: Int) -> CGFloat { center(i) - anchor }

    /// The middle of the gap before chip `i` (a pane's divider).
    func gapCenter(before i: Int) -> CGFloat {
        guard i > 0, i < count else { return leadingPad }
        return (starts[i - 1] + widths[i - 1] + starts[i]) / 2
    }

    /// The chip under `point` (points from the strip's leading edge) while the row sits at scroll
    /// offset `x`: each chip owns its width and half the gap on either side (a pane's wider gap
    /// splits at its divider); nil past either end.
    func index(at point: CGFloat, offset x: CGFloat) -> Int? {
        guard count > 0 else { return nil }
        let rowX = point + x
        guard rowX >= starts[0] - gap / 2, rowX < starts[count - 1] + widths[count - 1] + gap / 2 else { return nil }
        // The last chip whose share starts at or before `rowX` (its share starts mid-gap before it).
        var low = 0, high = count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if gapCenter(before: mid) <= rowX { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// The page a scroll offset shows, as a fraction between two pages (below 0 and past the
    /// last page while the strip rubber-bands at an end).
    func position(offset x: CGFloat) -> CGFloat {
        guard count > 1 else { return count == 1 ? (x - offset(0)) / max(1, (widths[0] + gap)) : 0 }
        let first = offset(0)
        if x <= first { return (x - first) / max(1, offset(1) - first) }
        let last = offset(count - 1)
        if x > last {
            let before = offset(count - 2)
            return CGFloat(count - 1) + (x - last) / max(1, last - before)
        }
        // The first page at or past `x` (offsets rise with the index).
        var low = 1, high = count - 1
        while low < high {
            let mid = (low + high) / 2
            if offset(mid) >= x { high = mid } else { low = mid + 1 }
        }
        let previous = offset(low - 1), next = offset(low)
        return CGFloat(low - 1) + (x - previous) / max(1, next - previous)
    }

    /// The scroll offset that shows the fractional page `position`, between the offsets of the two
    /// pages around it (the inverse of `position(offset:)` between the first and the last page).
    /// The row stops at its ends: a page swipe that rubber-bands past the first or the last tab
    /// leaves the strip there (`ContentPaging`).
    func offset(atPosition position: CGFloat) -> CGFloat {
        guard count > 0, position.isFinite else { return 0 }
        let p = min(max(position, 0), CGFloat(count - 1))
        let low = Int(p.rounded(.down)), high = min(count - 1, low + 1)
        let t = p - CGFloat(low)
        return offset(low) + (offset(high) - offset(low)) * t
    }

    /// The chips any part of which lies between `from` and `to` (row coordinates): the ones the
    /// strip draws. Empty when none does.
    func chips(from: CGFloat, to: CGFloat) -> Range<Int> {
        guard count > 0, from <= to else { return 0..<0 }
        // The first chip whose trailing edge reaches `from`.
        var low = 0, high = count
        while low < high {
            let mid = (low + high) / 2
            if starts[mid] + widths[mid] >= from { high = mid } else { low = mid + 1 }
        }
        let first = low
        // The first chip that starts past `to`.
        low = first
        high = count
        while low < high {
            let mid = (low + high) / 2
            if starts[mid] > to { high = mid } else { low = mid + 1 }
        }
        return first..<max(first, low)
    }

    /// The page a release settles on: one page at most from `start` (the page the drag began
    /// on), toward a fling's direction, else the nearest page to where the scroll would stop.
    func target(start: Int, projected x: CGFloat, velocity: CGFloat) -> Int {
        guard count > 0 else { return 0 }
        let low = max(0, start - 1), high = min(count - 1, start + 1)
        let page: Int
        if abs(velocity) > StripPaging.flingVelocity {
            page = start + (velocity > 0 ? 1 : -1)
        } else {
            page = Int(position(offset: x).rounded())
        }
        return min(max(page, low), high)
    }

    /// Points per second past which a release pages toward the fling (UIKit's paging scroll
    /// view turns the page on a short flick).
    static let flingVelocity: CGFloat = 220

    /// A drag stops at the first and the last page: past an end there is no tab to show, so the
    /// row does not move at all (Aziz, 2026-11-24: no swipe where there is no tab).
    static func clamp(_ x: CGFloat, low: CGFloat, high: CGFloat) -> CGFloat {
        min(max(x, low), high)
    }

    /// The widest a chip may be on a strip `viewport` wide: narrow enough that a neighbor always
    /// shows `peek` points on either side, so the row reads as paged (more tabs, New Tab).
    static func chipMaxWidth(viewport: CGFloat, gap: CGFloat, cap: CGFloat, peek: CGFloat = 36) -> CGFloat {
        max(60, min(cap, viewport - 2 * (gap + peek)))
    }

    /// The width of the one highlight capsule at the anchor when the row shows `position`: the
    /// width of the chip under it, blending into the next chip's as the row moves between them,
    /// so the highlight always wraps the chip in the middle and nothing else lights up.
    func highlightWidth(position: CGFloat) -> CGFloat {
        guard !widths.isEmpty else { return 0 }
        let p = min(max(position, 0), CGFloat(count - 1))
        let i = Int(p.rounded(.down)), j = min(count - 1, i + 1)
        let t = p - CGFloat(i)
        return widths[i] + (widths[j] - widths[i]) * t
    }

    /// Where the last chip (New Tab) starts in the strip's own coordinates while the row sits at
    /// offset `x`: in its place once the row brings it in, and until then held at the trailing
    /// edge with `peek` points of it in view (Aziz, 2026-12-04: "ensure that a part of it is always
    /// visible"), never over the chip in the middle. The chips before it slide under it.
    func heldLastStart(offset x: CGFloat, peek: CGFloat) -> CGFloat? {
        guard let start = starts.last else { return nil }
        let middleEnd = anchor + highlightWidth(position: position(offset: x)) / 2
        return min(start - x, max(viewport - peek, middleEnd + 2))
    }

    /// How much of the last chip's (New Tab's) title shows while the row sits at offset `x`, 0 to 1:
    /// none while any of the title would reach the strip's soft trailing edge (`edge` points wide),
    /// all of it once its end is `ramp` points clear of that edge, fading in between. Held at the
    /// trailing edge or beside the current tab, the chip is its "+" alone, never a title cut under
    /// Tabs (App Store frames, 2026-12-05: "+ Ne" beside "bakery-site", "+ N" beside "Claude Code");
    /// the title fades in as the row brings the chip in. `inset`: the chip's room after its title
    /// (its padding).
    func lastTitleOpacity(offset x: CGFloat, peek: CGFloat, inset: CGFloat, edge: CGFloat, ramp: CGFloat) -> CGFloat {
        guard let start = heldLastStart(offset: x, peek: peek), let width = widths.last else { return 1 }
        let clearance = (viewport - edge) - (start + width - inset)
        guard ramp > 0 else { return clearance >= 0 ? 1 : 0 }
        return min(1, max(0, clearance / ramp))
    }

    /// The row's full width.
    var contentWidth: CGFloat {
        guard let start = starts.last, let width = widths.last else { return leadingPad + trailingPad }
        return start + width + trailingPad
    }
}
