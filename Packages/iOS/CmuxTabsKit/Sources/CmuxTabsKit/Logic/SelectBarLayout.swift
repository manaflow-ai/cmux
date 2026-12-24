import CoreGraphics

/// Select Tabs' top row: the leading group (Close, More), the title ("3 Selected") and Done, placed
/// in one pass over one width, so no two can share a point whatever the row's width, the words'
/// lengths or the text size.
///
/// The row had no layout of its own: each control was put at a point of the screen, the count
/// was a pill at another point over the first cards, and a host's bar drew its title in the same
/// row without knowing the controls' widths. A wider leading group, a longer title or a narrower
/// screen then drew one over the other.
///
/// The rule, in order: Done keeps its width at the trailing edge (the way out is never squeezed);
/// the leading group keeps its own width unless that leaves the title less than `minTitle`; the
/// title takes what is left between them, centred on the row where that fits and moved into the
/// free span where it does not, and truncates past it. Spans are in the row's own points from its
/// leading edge.
struct SelectBarLayout: Equatable, Sendable {
    /// The row's width.
    var width: CGFloat
    /// Clear points kept between two neighbours.
    var spacing: CGFloat = 8
    /// What the title keeps before the leading group gives way (or its own width, when less).
    var minTitle: CGFloat = 72

    struct Span: Equatable, Sendable {
        var minX: CGFloat
        var width: CGFloat
        var maxX: CGFloat { minX + width }
        var midX: CGFloat { minX + width / 2 }
    }

    struct Frames: Equatable, Sendable {
        var leading: Span
        var title: Span
        var trailing: Span
    }

    /// Where each part goes, given the width each asks for.
    func frames(leading: CGFloat, title: CGFloat, trailing: CGFloat) -> Frames {
        let width = max(0, self.width)
        let done = min(max(0, trailing), width)
        let doneSpan = Span(minX: width - done, width: done)
        // The free span ends a gap before Done.
        let freeMax = max(0, doneSpan.minX - (done > 0 ? spacing : 0))
        let titleLeast = min(max(0, title), minTitle)
        let lead = min(max(0, leading), max(0, freeMax - (titleLeast > 0 ? titleLeast + spacing : 0)))
        let freeMin = min(freeMax, lead > 0 ? lead + spacing : 0)
        let titleWidth = min(max(0, title), freeMax - freeMin)
        let centred = (width - titleWidth) / 2
        let titleX = min(max(centred, freeMin), freeMax - titleWidth)
        return Frames(leading: Span(minX: 0, width: lead), title: Span(minX: titleX, width: titleWidth), trailing: doneSpan)
    }
}
