#if canImport(UIKit)
import QuartzCore
import UIKit

/// Calls back at each display frame while there is something to pace: the transcript applies
/// other people's live changes at most once a frame (`ConversationLiveChangeGate`), and this is
/// the frame. The display link runs only from a change that spent a frame until a frame with
/// nothing to apply.
@MainActor
final class ConversationLiveFramePacer: NSObject {
    private var link: CADisplayLink?
    private var onFrame: (@MainActor () -> Bool)?

    /// Calls `onFrame` at each display frame from the next one on, until it returns false.
    func start(_ onFrame: @escaping @MainActor () -> Bool) {
        self.onFrame = onFrame
        guard link == nil else { return }
        // The link holds this object until it stops; the callback holds its owner weakly, so a
        // released owner's next frame returns false and ends it.
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
        onFrame = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        if onFrame?() != true { stop() }
    }
}
#endif
