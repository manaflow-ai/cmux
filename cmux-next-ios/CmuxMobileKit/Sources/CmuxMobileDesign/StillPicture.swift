#if os(iOS)
import CmuxSpinner
import SwiftUI

extension EnvironmentValues {
    /// The view is drawn once into a frozen picture of its page (a tab's preview in the dock, the
    /// tab grid's card picture, a dragged card): nothing in it moves or ticks, and a view that
    /// moves (a spinner, a symbol effect, a shimmer, a clock) draws its frame at rest, in SwiftUI.
    /// A moving system view in a picture drew as a yellow square with a red prohibited sign (Aziz,
    /// 2026-12-04: the subagent card's dots and the Working row's spinner in the zoomed-out grid),
    /// and a moving one redraws the still it is in on every tick. Set by `cmuxMobileStill()`.
    @Entry public var cmuxMobileDrawsStill = false
}

extension View {
    /// Draws this view as a frozen picture (`cmuxMobileDrawsStill`): every moving view in it at rest,
    /// the spinners too (`cmuxSpinnerDrawsStill`, CmuxSpinner's own rest frame). A view that moves
    /// reads `cmuxMobileDrawsStill` and draws its rest frame; a spinner is a `CmuxSpinner`, never a
    /// `ProgressView`.
    public func cmuxMobileStill(_ still: Bool = true) -> some View {
        environment(\.cmuxMobileDrawsStill, still)
            .environment(\.cmuxSpinnerDrawsStill, still)
    }
}
#endif
