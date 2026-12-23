import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CmuxNextWakeups
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// Tells the page the first row in view while it draws nothing of the transcript itself (Metal only): the page's own one, hidden
/// under the app's, goes there too, and reads older history, and drops what a running chat has no room for, by its own rules
/// (webviews metalRows/useAppReader.ts). A reader who only scrolled the app's was left with the rows the page opened with.
@MainActor
final class AgentPaneMetalTopRow {
    /// The page draws its rows again at each, so not at every frame of a scroll.
    private static let step: Duration = .milliseconds(100)
    private let steps = DemandTimer(owner: "agent-pane.metal.top-row")
    private var told: String?, next: String?

    /// A frame drew `viewport`; `tell` takes its first row, a step after the view moved to it.
    func drew(_ viewport: TranscriptViewport, tell: @escaping @MainActor (String) -> Void) {
        let document = viewport.document
        guard let first = viewport.lastFrameVisible.first(where: { $0.y + Double($0.block.height) > 0 }), first.index < document.blockCount else { return }
        let row = document.items[Int(document.blocks[first.index].item)].id
        guard row != next ?? told else { return }
        let waits = next != nil
        next = row
        guard !waits else { return }
        steps.schedule(after: Self.step) { @MainActor [weak self] in
            guard let self, let next = self.next else { return }
            self.next = nil
            guard next != self.told else { return }
            self.told = next
            tell(next)
        }
    }

    /// The page is at the chat's end, or has another list: it was told of no row.
    func forget() {
        steps.cancel()
        (told, next) = (nil, nil)
    }
}
#endif
