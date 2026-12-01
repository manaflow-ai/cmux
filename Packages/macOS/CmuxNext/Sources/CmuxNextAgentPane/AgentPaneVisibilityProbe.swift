import AppKit
import CmuxNextCompat
import CmuxNextWakeups

/// A zero-size subview of an agent pane that says when the pane may have come into sight: it
/// moved to a window, it or an ancestor was shown or hidden, or its window's occlusion changed. The pane's
/// ``AgentPaneFramePacer`` then delivers the frames it held while nobody could see the pane, and
/// Session Info's running-row wave starts or stops its loop. Kept off ``AgentPaneView``, whose
/// type is at its size limit.
@MainActor final class AgentPaneVisibilityProbe: NSView {
    var onChange: (@MainActor () -> Void)?
    /// The window whose occlusion it follows (the app's one occlusion observer, ``FrameScheduler/followSight(of:owner:_:)``).
    private weak var followed: NSWindow?
    /// The late look after an occlusion change (``relookDelay``).
    private let relook = DemandTimer(owner: "AgentPaneVisibilityProbe.relook")

    /// How long after an occlusion change it looks once more. A Space switch can post occlusion before
    /// `isOnActiveSpace` turns true, and the pacer's sight reads it: a look right then, and even after that pass's
    /// commit, read the chat as hidden, so a shown chat kept its stream out and its frames held until a click
    /// (AgentPaneMissedSightTests). By this time the switch has landed.
    static let relookDelay: Duration = .milliseconds(400)

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let followed, followed !== window { FrameScheduler.unfollowSight(of: followed, owner: self) }
        followed = window
        relook.cancel()
        if let window {
            FrameScheduler.followSight(of: window, owner: self) { [weak self] in self?.occlusionChanged() }
        }
        onChange?()
    }

    private func occlusionChanged() {
        onChange?()
        // Once more after this pass's commit, and once the change has surely landed.
        AfterFrameCommit().run { [weak self] in self?.onChange?() }
        relook.schedule(after: Self.relookDelay) { @MainActor [weak self] in
            guard let self, window != nil else { return }
            onChange?()
        }
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        onChange?()
    }

    /// It or an ancestor was hidden: the pane's chat rows host stops handing batches at once.
    /// Every other owner reads visibility again on a change, and a hidden pane is a no-op for them.
    override func viewDidHide() {
        super.viewDidHide()
        onChange?()
    }
}
