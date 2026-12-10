#if os(iOS)
import CmuxSpinner
import UIKit

/// The transcript's two paging spinners: one at the top edge of its rows while older turns are
/// waited for, one at the bottom edge while newer ones are.
///
/// A page that is not on this phone (the Mac reads it) shows its spinner at once. A page read off
/// this phone's disk, or one whose rows are being measured, shows it only once the wait has
/// lasted ``diskDelay``: those are a few milliseconds, and a spinner for them would only blink.
///
/// Each is a plain view over the list's content, in a block the layout keeps at that edge for as
/// long as turns can still come from it (`ChatTranscriptList.keepEdgeBlocks`): ``outer`` of
/// space, the spinner, ``inner`` of space, then the first (or last) row. No row, no cell, no
/// item, so it moves and resizes nothing; a page that lands goes in on the far side of the
/// block with the reader's rows held.
@MainActor
final class ChatEdgeSpinners {
    /// What an edge waits for.
    enum Wait: Equatable {
        case none
        /// A page off this phone's disk, or rows being measured: shown after ``diskDelay``.
        case phone
        /// A page the Mac reads: shown at once.
        case mac
    }

    enum Edge { case top, bottom }

    /// A wait on this phone shorter than this shows nothing.
    static let diskDelay: Double = 0.3
    /// The spinner's side.
    static let side: CGFloat = 20
    /// Space between the spinner and the rows' first (or last) content.
    static let inner: CGFloat = 94
    /// Space on the spinner's other side, to the end of the list. At rest the list's top inset ends
    /// about 15 pt under the header's buttons, so the spinner rests 80 pt under them.
    static let outer: CGFloat = 65
    /// The whole block: ``outer``, the spinner, ``inner``.
    static let block: CGFloat = outer + side + inner
    /// ``outer`` at the bottom edge. The Jump to bottom button shows while newer turns are on disk
    /// and its top is 40 pt above the end of the list at rest, so the spinner rests ``inner`` above
    /// it: the same clear space to the button as to the last row.
    static let outerBottom: CGFloat = 134
    /// The bottom edge's block: ``inner``, the spinner, ``outerBottom``.
    static let blockBottom: CGFloat = inner + side + outerBottom

    @MainActor private final class State {
        // placeholder-ok: turns that are not on this phone have nothing cached to stand in for them
        let view = CmuxSpinnerView(side: ChatEdgeSpinners.side, role: .inline)
        var since: CFTimeInterval?
        var fromMac = false
        var delay: Task<Void, Never>?
    }

    private let top = State()
    private let bottom = State()
    /// Called when a wait on this phone reaches ``diskDelay``: the list places the spinners again.
    var onDelay: (() -> Void)?

    init() {
        for state in [top, bottom] {
            state.view.isUserInteractionEnabled = false
            state.view.color = .tertiaryLabel
            state.view.layer.zPosition = 1
        }
    }

    /// Whether either spinner is drawn.
    var isShowing: Bool { top.view.isAnimating || bottom.view.isAnimating }
    /// Whether `edge`'s spinner is drawn (the bench and tests).
    func isShowing(_ edge: Edge) -> Bool { (edge == .top ? top : bottom).view.isAnimating }
    /// `edge`'s spinner's frame in the list's content, when drawn.
    func frame(_ edge: Edge) -> CGRect? {
        let view = (edge == .top ? top : bottom).view
        return view.isAnimating ? view.frame : nil
    }

    /// `edge` waits for `wait`; its spinner is centred on `center` (the list's content
    /// coordinates), or not drawn when there is no free space for it (`center` nil).
    func set(_ edge: Edge, wait: Wait, center: CGPoint?, in list: UIScrollView) {
        let state = edge == .top ? top : bottom
        guard wait != .none else {
            state.delay?.cancel()
            state.delay = nil
            state.since = nil
            state.fromMac = false
            if state.view.isAnimating { state.view.stopAnimating() }
            return
        }
        let now = CACurrentMediaTime()
        let since = state.since ?? now
        state.since = since
        // Once the Mac was waited for, the wait stays the Mac's until it ends (its page's rows
        // are measured after it arrives).
        if wait == .mac { state.fromMac = true }
        let due = state.fromMac || now - since >= Self.diskDelay
        if !due, state.delay == nil {
            let left = Self.diskDelay - (now - since)
            state.delay = Task { @MainActor [weak self, weak state] in
                try? await Task.sleep(for: .seconds(left))
                guard !Task.isCancelled, let state else { return }
                state.delay = nil
                self?.onDelay?()
            }
        }
        guard due, let center else {
            if state.view.isAnimating { state.view.stopAnimating() }
            return
        }
        if state.view.superview !== list { list.addSubview(state.view) }
        let frame = CGRect(x: (center.x - Self.side / 2).rounded(), y: (center.y - Self.side / 2).rounded(),
                           width: Self.side, height: Self.side)
        if state.view.frame != frame {
            UIView.performWithoutAnimation { state.view.frame = frame }
        }
        if !state.view.isAnimating { state.view.startAnimating() }
    }
}
#endif
