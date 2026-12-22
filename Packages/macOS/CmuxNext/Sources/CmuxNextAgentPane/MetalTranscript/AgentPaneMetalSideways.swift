public import AppKit
#if DEBUG || CMUX_BENCH_HOOKS
public import CmuxMetalTranscript
public import CmuxNextDesign

/// A sideways swipe over a table that runs past the column scrolls the table; anywhere else in the chat the layout's
/// column strip takes it, as over the page (`PageWebView+HorizontalScroll.swift`).
extension MetalTranscriptNSView: @retroactive HorizontalScrollClaiming {
    public func claimsHorizontalScroll(at point: NSPoint) -> Bool {
        bounds.contains(point) && surface.viewport.sidewaysBox(at: point) != nil
    }
}
#endif
