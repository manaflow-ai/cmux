// DEBUG and Demo builds only: the flood benchmark's drivers are never compiled into Production.
#if os(iOS) && DEBUG
import QuartzCore

/// DEBUG only. Drivers for the flood benchmark's agent workload (`TerminalFloodBench` in
/// CmuxMobileLive, `TerminalTypingWhileStreamingUITests`): they act on the terminal the way a
/// person does, through the same calls UIKit makes.
extension TerminalModel {
    /// One key typed into the terminal the way the software keyboard types it (`insertText` on
    /// the surface, then the caret query UIKit makes after every text change). Returns the main
    /// thread's milliseconds for the key; nil before the surface exists.
    public func benchTypeNativeKey(_ text: String) -> Double? {
        guard let surface = controller?.surface, surface.surface != nil else { return nil }
        let start = CACurrentMediaTime()
        surface.insertText(text)
        _ = surface.caretRect(for: surface.endOfDocument)
        return (CACurrentMediaTime() - start) * 1000
    }

    /// The terminal takes the keyboard, as a tap on it does, so UIKit's text system (its input
    /// delegate, the keyboard) is in the loop for each key.
    public func benchFocusTerminal() {
        controller?.focusTerminal()
    }

    /// The page as it is about to be committed (`TerminalScrollProbe`); nil before it has a grid.
    public func benchScrollSample(readRows: Bool = true) -> TerminalScrollProbe.Sample? {
        controller?.scrollProbeSample(readRows: readRows)
    }

    /// The scroll indicator's thumb in the window's coordinates (a UI test drags it); nil before UIKit made one.
    public func benchScrollThumbFrame() -> CGRect? {
        controller?.scrollProbeThumbFrame()
    }

    /// A fling at `velocity` points a second (negative: toward older rows), decelerating like
    /// UIScrollView through the scroll view's own delegate path.
    public func benchFling(velocity: CGFloat) {
        controller?.fling(velocity: velocity)
    }

    /// A fling up that runs out `pages` screens below the oldest row held.
    public func benchFlingToNearTop(leaving pages: CGFloat = 0.5) {
        controller?.flingToNearTop(leaving: pages)
    }

    /// A tap on Jump to bottom.
    public func benchJumpToBottom() {
        controller?.scrollToBottom(animated: true)
    }
}
#endif
