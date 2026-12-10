import CmuxNextAgentPane
import CmuxNextCompat
import Observation

/// Pushes a chat header's state to its page whenever it changes (cx-00n1): a split the user closes
/// from its own tab or the strip turns its header button off at once, not on the next pointer move.
/// Observes the store reads `state` makes, with one registration armed at a time (``SingleArmedTracking``):
/// a page read while it is armed runs untracked, so reads never add watchers; nothing polls.
@MainActor
final class AgentChatHeaderWatch {
    private let state: () -> AgentPaneHeaderState
    private let push: (AgentPaneHeaderState) -> Void
    private let tracking = SingleArmedTracking()
    private(set) var current = AgentPaneHeaderState() // the state the page was last given or read
    /// The last version given out, shared by every chat's watch: a chat rewired with a new watch
    /// (its tab rekeyed) never goes back below what its page already has.
    private static var versions = 0
    var armings: Int { tracking.armings } // registrations armed (tests: one per change, never one per read)

    init(state: @escaping () -> AgentPaneHeaderState, push: @escaping (AgentPaneHeaderState) -> Void) { (self.state, self.push) = (state, push) }

    /// The state now, watched from here: the header's wiring arms it, and the page's reads
    /// (`pane.tabState`) read it again, so a read made before the store listed the chat still starts
    /// the pushes once it does.
    @discardableResult func read() -> AgentPaneHeaderState { arm(); return current }

    private func arm() {
        let armings = tracking.armings
        var next = evaluate()
        // An untracked run that differs from what the armed registration read: `state` now reads a value it does not
        // observe (the chat got its record, its session). Arm once more, so the new reads are watched too.
        if tracking.armings == armings, !next.shows(current) { tracking.rearm(); next = evaluate() }
        if next.shows(current) { next.version = current.version } else { Self.versions += 1; next.version = Self.versions }
        current = next
    }

    private func evaluate() -> AgentPaneHeaderState { // task-owner: one hop per observed change, re-arms itself; ends with the watch
        tracking.track(shape: [], state) { [weak self] in Task { @MainActor [weak self] in self?.changed() } }
    }

    private func changed() {
        let before = current
        arm()
        if current != before { push(current) }
    }
}
