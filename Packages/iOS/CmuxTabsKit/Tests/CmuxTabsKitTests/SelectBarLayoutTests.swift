import CoreGraphics
import Testing
@testable import CmuxTabsKit

/// Select Tabs' top row (`SelectBarLayout`): the leading group, the title and Done never share a
/// point, whatever the row's width and whatever width each asks for.
struct SelectBarLayoutTests {
    private typealias Span = SelectBarLayout.Span

    /// Row widths: narrower than any iPhone, each iPhone's (less the row's 20 pt margins), iPhone
    /// Duo's inner display and an iPad.
    private static let widths: [CGFloat] = [0, 40, 120, 200, 280, 335, 350, 362, 400, 700, 984, 1326]
    /// Close alone (about 70 pt), Close and More (about 130), and a long word for Close in another language.
    private static let leadings: [CGFloat] = [0, 70, 130, 240, 600]
    /// "Select Tabs", "3 Selected", "128 Selected" at the default size and the largest a bar's title takes.
    private static let titles: [CGFloat] = [0, 60, 96, 118, 180, 420]
    private static let trailings: [CGFloat] = [0, 48, 64]

    /// Every combination: the three spans are in order, inside the row, a gap apart, and no part
    /// is wider than it asked for.
    @Test func noTwoPartsShareAPointAtAnyWidth() {
        for width in Self.widths {
            let layout = SelectBarLayout(width: width)
            for leading in Self.leadings {
                for title in Self.titles {
                    for trailing in Self.trailings {
                        let f = layout.frames(leading: leading, title: title, trailing: trailing)
                        let what = "width \(width), leading \(leading), title \(title), trailing \(trailing): \(f)"
                        for span in [f.leading, f.title, f.trailing] {
                            #expect(span.width >= 0 && span.minX >= 0 && span.maxX <= width + 0.001, "\(what)")
                        }
                        #expect(f.leading.width <= leading && f.title.width <= title && f.trailing.width <= trailing, "\(what)")
                        // In order, and a gap between any two that are drawn.
                        #expect(f.leading.maxX <= f.title.minX + 0.001 && f.title.maxX <= f.trailing.minX + 0.001, "\(what)")
                        if f.leading.width > 0, f.title.width > 0 { #expect(f.title.minX - f.leading.maxX >= layout.spacing - 0.001, "\(what)") }
                        if f.title.width > 0, f.trailing.width > 0 { #expect(f.trailing.minX - f.title.maxX >= layout.spacing - 0.001, "\(what)") }
                        if f.leading.width > 0, f.trailing.width > 0 { #expect(f.trailing.minX - f.leading.maxX >= layout.spacing - 0.001, "\(what)") }
                    }
                }
            }
        }
    }

    /// With room, each part has the width it asked for and the title sits on the row's middle.
    @Test func theTitleIsCentredOnTheRowWhenItFits() {
        let f = SelectBarLayout(width: 400).frames(leading: 70, title: 96, trailing: 48)
        #expect(f.leading == Span(minX: 0, width: 70))
        #expect(f.trailing == Span(minX: 352, width: 48))
        #expect(f.title == Span(minX: 152, width: 96))
        #expect(f.title.midX == 200)
    }

    /// A leading group that reaches past where a centred title would start moves the title over,
    /// still whole, instead of running under it.
    @Test func aWideLeadingGroupMovesTheTitleOver() {
        let f = SelectBarLayout(width: 362).frames(leading: 130, title: 118, trailing: 48)
        // Centred it would start at 122, inside the leading group (0...130).
        #expect(f.title.minX == 138 && f.title.width == 118)
        #expect(f.title.maxX <= f.trailing.minX - 8)
    }

    /// With no room for all of it, the title truncates in what is left between the two sides.
    @Test func aTitleThatDoesNotFitTruncatesBetweenTheSides() {
        let f = SelectBarLayout(width: 280).frames(leading: 130, title: 180, trailing: 48)
        #expect(f.leading.width == 130 && f.trailing.width == 48)
        #expect(f.title == Span(minX: 138, width: 86))
    }

    /// Done keeps its width first, then the title its least, and the leading group gives way last
    /// of the three: on a row too narrow for all, the way out and the count stay readable.
    @Test func theLeadingGroupGivesWayBeforeTheTitlesLeast() {
        let layout = SelectBarLayout(width: 200)
        let f = layout.frames(leading: 240, title: 118, trailing: 48)
        #expect(f.trailing == Span(minX: 152, width: 48))
        #expect(f.title.width == layout.minTitle)
        #expect(f.leading.width == 200 - 48 - 8 - layout.minTitle - 8)
        // A title shorter than the least keeps its own width, no more.
        let short = layout.frames(leading: 240, title: 40, trailing: 48)
        #expect(short.title.width == 40 && short.leading.width == 200 - 48 - 8 - 40 - 8)
    }

    /// A row narrower than Done alone: Done takes it all, and the others are not drawn over it.
    @Test func aRowNarrowerThanDoneHoldsOnlyDone() {
        let f = SelectBarLayout(width: 40).frames(leading: 130, title: 118, trailing: 48)
        #expect(f.trailing == Span(minX: 0, width: 40))
        #expect(f.leading.width == 0 && f.title.width == 0)
    }

    /// No leading group (nothing to offer there): the title is centred, with no gap kept for it.
    @Test func withoutALeadingGroupTheTitleStartsAtTheRowsEdge() {
        let f = SelectBarLayout(width: 120).frames(leading: 0, title: 118, trailing: 48)
        #expect(f.title == Span(minX: 0, width: 64))
    }
}
