import CmuxNextCompat
import CmuxNextWakeups

/// The folder a New Tab key gives in the pane a waiting New Tab page is prepared for, watched.
///
/// The app gives its waiting New Tab page the context a New Tab key in the focused pane gives, a settle after the
/// pane, its selected tab or the remembered choices change. The folder of that context is read from the selected tab
/// (a terminal's folder as its shell last reported it) and, when that tab has none, from the pane's other work. Both
/// change while the pane and its tab stay the same: a `cd` in the terminal, a shell that starts in another folder
/// than the one asked for, a tab of the pane that closes. The waiting page then kept the folder from before and the
/// key gave another, so the page the key took owed a frame of the new context (films of 2026-12-08, New Tab from a
/// terminal tab: one refresh of the page with another folder's name, 12 of 12 takes).
///
/// One Observation registration is armed at a time (``SingleArmedTracking``), on the values the folder was read
/// from. Nothing polls: a turn that changes none of those values does no work here. A change asks in the main
/// queue's next turn, never inside the write that made it.
@MainActor
public final class AgentPaneNewTabFolderWatch {
    private var shape: [AnyHashable] = []
    private var folder: () -> String? = { nil }
    private var changed: () -> Void = {}
    private let tracking = SingleArmedTracking()
    /// The folder read last.
    public private(set) var last: String?
    /// Registrations armed (tests: one for each change, never one for each read).
    public var armings: Int { tracking.armings }

    public init() {}

    /// Reads the folder now and watches what it was read from. The caller reads at each of its prepares.
    /// - Parameters:
    ///   - shape: What `folder` walks without observing it (the pane, its selected tab): another shape arms again.
    ///   - folder: The folder a New Tab key gives now.
    ///   - changed: Runs a turn after a value `folder` read changed, when the folder is another one than read last.
    @discardableResult
    public func watch(shape: [AnyHashable], folder: @escaping () -> String?, changed: @escaping () -> Void) -> String? {
        if shape != self.shape { tracking.rearm() }
        (self.shape, self.folder, self.changed) = (shape, folder, changed)
        return read()
    }

    private func read() -> String? {
        let armings = tracking.armings
        var next = evaluate()
        // An untracked run that reads another folder: `folder` read a value the armed registration does not observe.
        // Arm once more, so that what it reads now is watched too.
        if tracking.armings == armings, next != last { tracking.rearm(); next = evaluate() }
        last = next
        return next
    }

    private func evaluate() -> String? {
        tracking.track(shape: [], folder) { [weak self] in MainDelivery().later { [weak self] in self?.fired() } }
    }

    private func fired() {
        let before = last
        if read() != before { changed() }
    }
}
