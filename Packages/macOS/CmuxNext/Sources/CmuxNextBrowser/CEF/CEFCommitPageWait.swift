import AppKit

/// One page that took its pane's next size ahead of a layout commit (``CEFTabContentView`` as a `PaneCommitSurface`,
/// with no resize fence): it notes when the page laid out at that size (``CEFCommitLayoutWait/laidOut``), or that it
/// had not by ``readyFrames`` display frames, and asks for `release` at ``releaseFrames`` frames when the page still
/// holds that size then (a commit that never showed).
///
/// No commit waits for it: the page reports to its commit in the change's own turn, so the change shows in the next
/// display frame and a page that lays out late trails its pane (the user's rule, 2026-11-28: "resizing windows or panes
/// should never be blocked by waiting for something for any reason"). How each page's layout went is counted in
/// `debug.cef` `tracker` (``Ending``) and measures how far pages trail.
final class CEFCommitPageWait {
    /// Display frames until a page that has not laid out counts as late (``Ending/atBound``).
    static let readyFrames = 2
    /// Display frames until a size taken ahead for a commit that has not shown goes (the commit shows at most 4 frames
    /// after its change).
    static let releaseFrames = 8

    /// The page's answer (done once the layout is noted, or the wait ended): what a test awaits.
    var answerTask: Task<Void, Never>? { answer }
    /// Whether the page's layout at the size is still to be noted.
    private var measuring = true
    private var release: (@MainActor () -> Void)?
    private var stopFrames: (@MainActor () -> Void)?
    private var answer: Task<Void, Never>?
    private var frames = 0
    /// In a frame's tick: the tick's own answer stops the frames, not a call back into the frame source.
    private var inFrame = false

    /// Starts the wait now.
    /// - Parameters:
    ///   - tab: the page that took the size.
    ///   - view: a view in the page's window, whose display frames bound the wait.
    ///   - pixels: the page's viewport at the commit's size, in device pixels.
    ///   - wait: how the page answers and the frames come (``CEFPaneHost/commitLayoutWait``).
    ///   - release: lets the size taken ahead go; called at most once, never after ``holdEnded()`` or ``cancel()``.
    init(tab: CEFTab, view: NSView, pixels: CGSize, using wait: CEFCommitLayoutWait,
         release: @escaping @MainActor () -> Void) {
        self.release = release
        stopFrames = wait.frames(view) { [weak self] last in self?.frame(last: last) ?? false }
        let laidOut = wait.laidOut
        let asked = CEFTrackerStats.now()
        answer = Task { [weak self, weak tab] in
            guard let tab, await laidOut(tab, pixels), let self, !Task.isCancelled else { return }
            guard self.measuring else {
                // The page was counted late at the bound before it answered: late, not lost.
                CEFHostView.trackerStats.commitAnswersLate += 1
                return
            }
            CEFHostView.trackerStats.commitAnswerSeconds += CEFTrackerStats.now() - asked
            self.report(.answered)
        }
    }

    /// The page's hold of the size ended (its commit showed, or the change went): nothing is left to release, and the
    /// frames stop once the page's layout is noted.
    func holdEnded() {
        release = nil
        if !measuring, !inFrame { stop() }
    }

    /// How the page's layout went (`debug.cef` `tracker`: `commit_answered`, `commit_at_bound`, `commit_left`).
    enum Ending {
        /// The page laid out at the size.
        case answered
        /// The page had not laid out by ``readyFrames``.
        case atBound
        /// The page hid, left its pane or its window stopped giving frames.
        case left
    }

    /// Notes the page's layout now, if not yet: by default the page hides or leaves its pane (it draws nothing more for
    /// this commit).
    func report(_ ending: Ending = .left) {
        guard measuring else { return }
        measuring = false
        switch ending {
        case .answered: CEFHostView.trackerStats.commitWaitsAnswered += 1
        case .atBound: CEFHostView.trackerStats.commitWaitsAtBound += 1
        case .left: CEFHostView.trackerStats.commitWaitsLeft += 1
        }
        if release == nil, !inFrame { stop() }
    }

    /// Ends the wait with no note and no release (a later change replaced it).
    func cancel() {
        measuring = false
        release = nil
        answer?.cancel()
        answer = nil
        stop()
    }

    private func frame(last: Bool) -> Bool {
        inFrame = true
        defer { inFrame = false }
        frames += 1
        if last { report(.left) } else if frames >= Self.readyFrames { report(.atBound) }
        if last || frames >= Self.releaseFrames, let release {
            self.release = nil
            release()
        }
        let ticking = measuring || release != nil
        if !ticking { stopFrames = nil }
        return ticking
    }

    private func stop() {
        let stop = stopFrames
        stopFrames = nil
        stop?()
    }
}
