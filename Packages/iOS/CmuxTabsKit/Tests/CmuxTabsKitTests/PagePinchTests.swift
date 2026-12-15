@testable import CmuxTabsKit
import Foundation
import Testing

/// Aziz, 2026-12-14: the pinch that leaves a tab took a web page's own pinch zoom. Safari decides
/// when the pinch begins: a page that can still zoom out keeps the whole pinch.
struct PagePinchTests {
    /// A page that could zoom out when the pinch began keeps it, however far the fingers close.
    @Test func zoomedInPageKeepsTheWholePinch() {
        for scale in [1.0, 0.99, 0.96, 0.9, 0.5, 0.2] as [CGFloat] {
            #expect(PagePinch.decide(couldZoomOut: true, scale: scale) == .rejected)
        }
    }

    /// At its smallest zoom, closing past 0.96 opens the grid; before that, wait.
    @Test func pageAtMinimumZoomOpensTheGridOnAPinchIn() {
        #expect(PagePinch.decide(couldZoomOut: false, scale: 1.0) == .pending)
        #expect(PagePinch.decide(couldZoomOut: false, scale: 0.98) == .pending)
        #expect(PagePinch.decide(couldZoomOut: false, scale: 0.96) == .engaged)
        #expect(PagePinch.decide(couldZoomOut: false, scale: 0.5) == .engaged)
    }

    /// A spread always zooms the page.
    @Test func pinchOutBelongsToThePage() {
        #expect(PagePinch.decide(couldZoomOut: false, scale: 1.01) == .rejected)
        #expect(PagePinch.decide(couldZoomOut: true, scale: 1.5) == .rejected)
    }

    @Test func canZoomOutComparesWithTheSmallestZoom() {
        #expect(TabsKitPageZoom.canZoomOut(zoomScale: 2, minimumZoomScale: 1))
        #expect(TabsKitPageZoom.canZoomOut(zoomScale: 1.05, minimumZoomScale: 1))
        #expect(!TabsKitPageZoom.canZoomOut(zoomScale: 1, minimumZoomScale: 1))
        // A hair above it (a rounding, a bounce's end) is at its smallest.
        #expect(!TabsKitPageZoom.canZoomOut(zoomScale: 1.005, minimumZoomScale: 1))
        // Below it (the rubber band of a pinch past it) is too.
        #expect(!TabsKitPageZoom.canZoomOut(zoomScale: 0.8, minimumZoomScale: 1))
        // Scales relative to the minimum (a wide page fit to the screen).
        #expect(TabsKitPageZoom.canZoomOut(zoomScale: 0.5, minimumZoomScale: 0.4))
        #expect(!TabsKitPageZoom.canZoomOut(zoomScale: 0.402, minimumZoomScale: 0.4))
    }
}
