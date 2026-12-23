import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CmuxNextWakeups
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// Tells the page where the view is while it draws nothing of the transcript itself (Metal only): the page's own one, hidden
/// under the app's, goes there too, reads older history, drops what a running chat has no room for, and lights the prompts in view on
/// its rail, by its own rules (webviews metalRows/useAppReader.ts). A reader who only scrolled the app's was left with the rows the
/// page opened with.
@MainActor
final class AgentPaneMetalTopRow {
    /// The page draws its rows again at each, so not at every frame of a scroll.
    private static let step: Duration = .milliseconds(100)
    private let steps = DemandTimer(owner: "agent-pane.metal.top-row")
    private var told: RowPlace?
    /// What the last frame drew, by how far down it was and how tall the chat.
    private var drawn: SIMD2<Double>?, waits = false

    /// A frame drew `viewport`; `tell` takes where that is, a step after the view moved. `row`: the page's row an item is of, nil for
    /// none.
    func drew(_ viewport: TranscriptViewport, row: @escaping @MainActor (String) -> String?, tell: @escaping @MainActor (RowPlace) -> Void) {
        let now = SIMD2(viewport.offset, viewport.document.totalHeight)
        guard now != drawn else { return }
        drawn = now
        guard !waits else { return }
        waits = true
        steps.schedule(after: Self.step) { @MainActor [weak self, weak viewport] in
            guard let self, let viewport else { return }
            self.waits = false
            guard var place = viewport.place(row) else { return }
            place.within = (place.within * 10).rounded() / 10
            guard place != self.told else { return }
            self.told = place
            tell(place)
        }
    }

    /// The page is at the chat's end, or has another list: it was told of no row.
    func forget() {
        steps.cancel()
        (told, drawn, waits) = (nil, nil, false)
    }
}
#endif
