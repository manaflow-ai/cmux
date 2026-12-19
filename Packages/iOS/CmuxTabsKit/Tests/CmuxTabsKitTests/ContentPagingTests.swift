@testable import CmuxTabsKit
import CoreGraphics
import Foundation
import Testing

/// The page swipe's rules (`ContentPaging`): which tab a swipe heads to, how the page follows the
/// finger and bands past the ends, where it settles, and who keeps a touch.
struct ContentPagingTests {
    private let width: CGFloat = 402

    // MARK: Which tab

    /// The finger moving toward the leading edge brings the next tab in; toward the trailing edge,
    /// the previous one. Past either end there is none.
    @Test func neighbourIsTheNextOrPreviousTab() {
        #expect(ContentPaging.neighbour(of: 1, count: 3, translation: -40) == 2)
        #expect(ContentPaging.neighbour(of: 1, count: 3, translation: 40) == 0)
        #expect(ContentPaging.neighbour(of: 0, count: 3, translation: 40) == nil)
        #expect(ContentPaging.neighbour(of: 2, count: 3, translation: -40) == nil)
        // A finger that has not moved, a single tab, no tabs, an index out of range: none.
        #expect(ContentPaging.neighbour(of: 1, count: 3, translation: 0) == nil)
        #expect(ContentPaging.neighbour(of: 0, count: 1, translation: -40) == nil)
        #expect(ContentPaging.neighbour(of: 0, count: 0, translation: -40) == nil)
        #expect(ContentPaging.neighbour(of: 5, count: 3, translation: -40) == nil)
    }

    // MARK: Following the finger

    /// Toward a neighbour the page moves with the finger, point for point, and never past it.
    @Test func pageFollowsTheFingerOneToOne() {
        for translation: CGFloat in [-1, -37, -200, -401, 1, 120, 400] {
            #expect(ContentPaging.offset(translation: translation, index: 1, count: 3, width: width) == translation)
        }
        #expect(ContentPaging.offset(translation: -900, index: 1, count: 3, width: width) == -width)
        #expect(ContentPaging.offset(translation: 900, index: 1, count: 3, width: width) == width)
        #expect(ContentPaging.offset(translation: 0, index: 1, count: 3, width: width) == 0)
    }

    /// Past the first tab (a rightward drag) or the last (a leftward one) the page rubber-bands:
    /// it moves less than the finger, keeps the finger's direction, grows with it, and never
    /// reaches a full page.
    @Test func pageRubberBandsPastTheEnds() {
        let first = ContentPaging.offset(translation: 100, index: 0, count: 3, width: width)
        let last = ContentPaging.offset(translation: -100, index: 2, count: 3, width: width)
        #expect(first > 0 && first < 100)
        #expect(last < 0 && last > -100)
        #expect(abs(first + last) < 0.001)
        let further = ContentPaging.offset(translation: 300, index: 0, count: 3, width: width)
        #expect(further > first && further < 300)
        #expect(ContentPaging.offset(translation: 50_000, index: 0, count: 3, width: width) < width)
        // A single tab bands both ways.
        #expect(ContentPaging.offset(translation: -60, index: 0, count: 1, width: width) < 0)
        #expect(ContentPaging.offset(translation: 60, index: 0, count: 1, width: width) > 0)
        // The other way from an end is a neighbour: 1:1 again.
        #expect(ContentPaging.offset(translation: -100, index: 0, count: 3, width: width) == -100)
        #expect(ContentPaging.offset(translation: 100, index: 2, count: 3, width: width) == 100)
    }

    /// UIScrollView's curve: about 0.55 of a short pull, flattening toward the page's width.
    @Test func rubberBandIsUIScrollViewsCurve() {
        let short = ContentPaging.rubberBand(4, dimension: width)
        #expect(abs(short - 4 * ContentPaging.bandCoefficient) < 0.05)
        let expected = (1 - 1 / (200 * 0.55 / width + 1)) * width
        #expect(abs(ContentPaging.rubberBand(200, dimension: width) - expected) < 0.001)
        #expect(ContentPaging.rubberBand(0, dimension: width) == 0)
        #expect(ContentPaging.rubberBand(-10, dimension: width) == 0)
        #expect(ContentPaging.rubberBand(10, dimension: 0) == 0)
    }

    /// The strip follows the page: tab `index` with the page half way to the next shows 0.5 past it.
    @Test func positionIsTheFractionalPageTheStripShows() {
        #expect(ContentPaging.position(index: 1, offset: 0, width: width) == 1)
        #expect(abs(ContentPaging.position(index: 1, offset: -width / 2, width: width) - 1.5) < 0.001)
        #expect(abs(ContentPaging.position(index: 1, offset: width / 4, width: width) - 0.75) < 0.001)
        #expect(ContentPaging.position(index: 2, offset: 0, width: 0) == 2)
    }

    // MARK: Release

    /// A slow release turns the page once it crossed half way; short of that it springs back.
    @Test func slowReleaseTurnsPastHalfAndSpringsBackShortOfIt() {
        let half = width * ContentPaging.commitFraction
        #expect(ContentPaging.target(index: 1, count: 3, offset: -(half + 1), velocity: -50, width: width) == 2)
        #expect(ContentPaging.target(index: 1, count: 3, offset: half + 1, velocity: 50, width: width) == 0)
        #expect(ContentPaging.target(index: 1, count: 3, offset: -(half - 1), velocity: -50, width: width) == 1)
        #expect(ContentPaging.target(index: 1, count: 3, offset: 60, velocity: 0, width: width) == 1)
        #expect(ContentPaging.target(index: 1, count: 3, offset: 0, velocity: 0, width: width) == 1)
    }

    /// A fling toward a neighbour turns to it however short the drag; a fling back springs back
    /// however far the page went.
    @Test func flingDecidesWhateverTheDistance() {
        let fling = ContentPaging.flingVelocity
        #expect(ContentPaging.target(index: 1, count: 3, offset: -30, velocity: -fling, width: width) == 2)
        #expect(ContentPaging.target(index: 1, count: 3, offset: 30, velocity: fling, width: width) == 0)
        #expect(ContentPaging.target(index: 1, count: 3, offset: -300, velocity: fling, width: width) == 1)
        #expect(ContentPaging.target(index: 1, count: 3, offset: 300, velocity: -fling * 3, width: width) == 1)
        // Just under the fling speed, the distance decides.
        #expect(ContentPaging.target(index: 1, count: 3, offset: -30, velocity: -(fling - 1), width: width) == 1)
        // A fling UIKit recognized on its last move reports no travel: its speed still turns the page
        // (a quick flick on a busy phone, seen on the iOS 27.2 simulator: dx 0 at 2,900 pt/s).
        #expect(ContentPaging.target(index: 1, count: 3, offset: 0, velocity: -fling * 9, width: width) == 2)
        #expect(ContentPaging.target(index: 1, count: 3, offset: 0, velocity: fling * 9, width: width) == 0)
        #expect(ContentPaging.target(index: 0, count: 3, offset: 0, velocity: fling * 9, width: width) == 0)
    }

    /// At the first or the last tab there is nothing to turn to: the page always springs back,
    /// never onto the New Tab chip past the last tab.
    @Test func releasePastAnEndSpringsBack() {
        #expect(ContentPaging.target(index: 0, count: 3, offset: 150, velocity: 2_000, width: width) == 0)
        #expect(ContentPaging.target(index: 2, count: 3, offset: -150, velocity: -2_000, width: width) == 2)
        #expect(ContentPaging.target(index: 0, count: 1, offset: -300, velocity: -2_000, width: width) == 0)
        // Out of range or nothing to page: clamped, never a crash.
        #expect(ContentPaging.target(index: 7, count: 3, offset: -300, velocity: -2_000, width: width) == 2)
        #expect(ContentPaging.target(index: 0, count: 0, offset: -300, velocity: -2_000, width: width) == 0)
        #expect(ContentPaging.target(index: 1, count: 3, offset: -300, velocity: -2_000, width: 0) == 1)
    }

    /// At most one page per swipe, however fast.
    @Test func neverMoreThanOnePage() {
        for index in 0..<5 {
            for velocity: CGFloat in [-9_000, -400, 0, 400, 9_000] {
                for offset: CGFloat in [-width, -250, -10, 0, 10, 250, width] {
                    let target = ContentPaging.target(index: index, count: 5, offset: offset, velocity: velocity, width: width)
                    #expect(abs(target - index) <= 1)
                }
            }
        }
    }

    /// The release spring starts at the finger's speed as a share of the travel left; never
    /// backward, capped for a wild flick, zero with no travel left.
    @Test func releaseSpringStartsAtTheFingersSpeed() {
        // 200 pt left at 400 pt/s: 2 travels per second.
        #expect(ContentPaging.unitVelocity(velocity: -400, from: -202, to: -402) == 2)
        #expect(ContentPaging.unitVelocity(velocity: 400, from: -202, to: -402) == 0)
        #expect(ContentPaging.unitVelocity(velocity: -90_000, from: -202, to: -402) == 12)
        #expect(ContentPaging.unitVelocity(velocity: -400, from: -402, to: -402) == 0)
        // Springing back toward 0 from a leftward pull, the finger moving right.
        #expect(ContentPaging.unitVelocity(velocity: 100, from: -50, to: 0) == 2)
    }

    // MARK: Who owns the touch

    @Test func onlyMoreSidewaysThanVerticalIsASwipe() {
        #expect(ContentPaging.isSideways(dx: -12, dy: 4))
        #expect(ContentPaging.isSideways(dx: 12, dy: -11))
        #expect(!ContentPaging.isSideways(dx: 10, dy: 10))
        #expect(!ContentPaging.isSideways(dx: 3, dy: -14))
        #expect(!ContentPaging.isSideways(dx: 0, dy: 0))
    }

    /// The leading edge strip is the back swipe's: left in left-to-right, right in right-to-left.
    @Test func leadingEdgeIsLeftForTheBackSwipe() {
        #expect(ContentPaging.inLeadingEdge(x: 0, width: width, rightToLeft: false))
        #expect(ContentPaging.inLeadingEdge(x: 20, width: width, rightToLeft: false))
        #expect(!ContentPaging.inLeadingEdge(x: 21, width: width, rightToLeft: false))
        #expect(!ContentPaging.inLeadingEdge(x: width - 5, width: width, rightToLeft: false))
        #expect(ContentPaging.inLeadingEdge(x: width - 5, width: width, rightToLeft: true))
        #expect(!ContentPaging.inLeadingEdge(x: 5 + 30, width: width, rightToLeft: true))
        #expect(ContentPaging.inLeadingEdge(x: 30, width: width, rightToLeft: false, reserve: 32))
    }

    /// The bar band keeps its own drags: the strip pages there, a bottom bar opens the grid.
    @Test func barBandIsTheBars() {
        #expect(ContentPaging.onBar(y: 40, height: 874, barInset: 110, barAtTop: true))
        #expect(!ContentPaging.onBar(y: 120, height: 874, barInset: 110, barAtTop: true))
        #expect(ContentPaging.onBar(y: 800, height: 874, barInset: 110, barAtTop: false))
        #expect(!ContentPaging.onBar(y: 700, height: 874, barInset: 110, barAtTop: false))
    }

    /// A finger held still before it moved was a press (selection, a menu, a lift), not a swipe.
    @Test func heldFingerIsAPress() {
        #expect(!ContentPaging.wasPress(held: 0.05))
        #expect(!ContentPaging.wasPress(held: ContentPaging.pressHold))
        #expect(ContentPaging.wasPress(held: ContentPaging.pressHold + 0.01))
        #expect(ContentPaging.wasPress(held: 0.6))
    }

    /// A horizontal scroller (a code block, a table, the key row) keeps a drag it can still
    /// scroll; at that edge, or when its content fits, the page swipe takes it.
    @Test func scrollerKeepsWhatItCanStillScroll() {
        // In the middle: both ways.
        #expect(ContentPaging.scrollerKeeps(offset: 100, minOffset: 0, maxOffset: 300, translation: -20))
        #expect(ContentPaging.scrollerKeeps(offset: 100, minOffset: 0, maxOffset: 300, translation: 20))
        // At its start: the finger moving right (toward the previous tab) is the page swipe's.
        #expect(!ContentPaging.scrollerKeeps(offset: 0, minOffset: 0, maxOffset: 300, translation: 20))
        #expect(ContentPaging.scrollerKeeps(offset: 0, minOffset: 0, maxOffset: 300, translation: -20))
        // At its end: the finger moving left (toward the next tab) is the page swipe's.
        #expect(!ContentPaging.scrollerKeeps(offset: 300, minOffset: 0, maxOffset: 300, translation: -20))
        #expect(ContentPaging.scrollerKeeps(offset: 300, minOffset: 0, maxOffset: 300, translation: 20))
        // Content that fits keeps nothing; neither does a finger that has not moved.
        #expect(!ContentPaging.scrollerKeeps(offset: 0, minOffset: 0, maxOffset: 0, translation: -20))
        #expect(!ContentPaging.scrollerKeeps(offset: 100, minOffset: 0, maxOffset: 300, translation: 0))
        // A content inset moves the start below zero.
        #expect(!ContentPaging.scrollerKeeps(offset: -16, minOffset: -16, maxOffset: 200, translation: 20))
    }

    // MARK: VoiceOver

    /// A three-finger swipe left scrolls to the trailing content, the next tab; right, the previous.
    @Test func voiceOverScrollTurnsOnePage() {
        #expect(ContentPaging.accessibilityTarget(trailing: true, index: 1, count: 3) == 2)
        #expect(ContentPaging.accessibilityTarget(trailing: false, index: 1, count: 3) == 0)
        #expect(ContentPaging.accessibilityTarget(trailing: true, index: 2, count: 3) == nil)
        #expect(ContentPaging.accessibilityTarget(trailing: false, index: 0, count: 3) == nil)
        #expect(ContentPaging.accessibilityTarget(trailing: nil, index: 1, count: 3) == nil)
    }
}
