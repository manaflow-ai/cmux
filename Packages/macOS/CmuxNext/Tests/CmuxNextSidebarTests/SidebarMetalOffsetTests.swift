import AppKit
@testable import CmuxNextSidebar
import Testing

/// The Metal rows scroll on whole device pixels, as AppKit places the list's layer: at a clip offset between two
/// pixels (the n5000 still, 71,807.25 pt at 2x) the Metal titles drew half a pixel below the row views'.
@MainActor
struct SidebarMetalOffsetTests {
    @Test func aClipBetweenTwoPixelsShowsOnTheNextPixel() {
        #expect(SidebarMetalList.shownOffset(71_807.25, scale: 2) == 71_807.5)
        #expect(SidebarMetalList.shownOffset(120.2, scale: 2) == 120)
        #expect(SidebarMetalList.shownOffset(120.3, scale: 1) == 120)
        #expect(SidebarMetalList.shownOffset(42, scale: 2) == 42)
    }
}
