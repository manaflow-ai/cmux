#if os(iOS)
import CmuxMobileDiff
import SwiftUI
import UIKit

/// A subagent's transcript on the chat's transcript list (`ChatTranscriptList`, a collection view
/// of measured rows): the reader's place holds while rows above them change height, which a
/// SwiftUI lazy stack did not do (it reset the transcript to its top, and a 15,000 pt answer
/// stalled its layout). This host does only what the chat's controller does that a subagent
/// screen needs, without its composer and keyboard: where the transcript opens, and following
/// its end while the subagent runs (`SubagentFollow`), and the "↓ N new" pill for rows that
/// arrive while the reader is away from it (`SubagentUnseen`). Holding the reader stays in the
/// list's layout.
@MainActor
final class SubagentTranscriptHost: UIViewController, UIScrollViewDelegate {
    let list: ChatTranscriptList
    private let running: () -> Bool
    /// Whether the end is followed (the reader on it, by their own scroll or at rest there).
    private(set) var follow: SubagentFollow {
        didSet { syncFollowing() }
    }
    /// The first layout with rows placed the transcript (its top, or its end while running).
    private(set) var positioned = false
    private var contentHeight: CGFloat = 0
    let probe: FollowProbe?
    /// Within this of the end counts as on it (a fling that stops just short while a row lands).
    static let endBand: CGFloat = 60
    /// The transcript's rows (the list's own, from the same memo).
    private let rows: () -> [TurnRow]
    /// The pill's count and jump, which the screen draws.
    let newRows: SubagentNewRows
    private var unseen = SubagentUnseen()
    /// The pill's jump is sliding to the end: the layout pass leaves the slide alone (it put the end
    /// back at once), and the pill stays until it lands, so a second tap on its place never reaches
    /// a row moving under it.
    private(set) var jumping = false
    /// Whether Reduce Motion is on (tests set it).
    var reducesMotion: () -> Bool = { UIAccessibility.isReduceMotionEnabled }

    private let store: AgentChatStore
    let subagentID: String

    init(store: AgentChatStore, subagentID: String, probe: FollowProbe? = nil, newRows: SubagentNewRows = SubagentNewRows()) {
        let source = ChatTranscriptSource.subagent(subagentID, store: store)
        let running = { source.runningTurn() != nil }
        self.store = store
        self.subagentID = subagentID
        self.running = running
        self.probe = probe
        self.newRows = newRows
        rows = { [unowned store] in
            guard let agent = store.subagent(subagentID) else { return [] }
            let turn = ChatTranscriptSource.turn(of: agent)
            return source.turnRows?(turn) ?? turn.rows
        }
        // Its own surface: following and disclosures are this transcript's, not the chat's.
        let surface = AgentChatSurface()
        // Laid out at once by this host: nothing is built before the width comes.
        list = ChatTranscriptList(store: store, surface: surface, source: source, waitsForWidth: true)
        // Opens on the end of a running subagent (following it), on the top of a finished one. A
        // finished one whose start is on disk (`SubagentWindow`) opens on its end, as a chat opens
        // on its newest turn: its top in memory is not its start, and older pages come back as the
        // reader scrolls up.
        follow = SubagentFollow(follows: running() || store.subagentItemsOnDisk(subagentID) > 0)
        super.init(nibName: nil, bundle: nil)
        list.scrollDelegate = self
        // A finished transcript opens at its top: its newest rows are not primed on the main thread.
        list.opensOnNewest = { [weak self] in self?.follow.follows ?? true }
        // A row above the reader that changes height moves nothing they see, unless the end of a
        // running subagent is followed (then the end stays in place).
        list.layout.followsBottom = { [weak self] in
            guard let self else { return false }
            return self.follow.sizeChangeAnchor(running: self.running()) == .bottom
        }
        list.didLayout = { [weak self] in self?.laidOut() }
        newRows.jump = { [weak self] in self?.jumpToEnd() }
        syncFollowing()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The end is kept in view: the reader is on it and the subagent runs.
    var follows: Bool { follow.follows && running() }

    /// The list reads from its surface (`following`) whether the end is followed. While it is not,
    /// the list anchors the reader (rows laid out or resized above them move nothing they see) and
    /// lays out streamed rows off screen only when they come into view. The surface is this host's
    /// own and said following always, so a reader away from the end was never anchored: each
    /// off-main layout landing above them moved what they read by its estimate's error (#47189
    /// review). It says `follows`, the state the layout's size-change anchor reads too.
    private func syncFollowing() {
        let follows = follows
        if list.surface.following != follows { list.surface.following = follows }
        // A reader away from the end reads older rows: none go to disk under them.
        store.holdSubagentWindow(subagentID, by: self, !follow.follows)
        countUnseen()
    }

    /// Back on the end at rest, the pages the reader brought back go to disk again.
    private func trimIfResting() {
        guard follow.follows, !jumping, store.subagentOverWindow(subagentID) else { return }
        let scrollView = list.collectionView
        guard !scrollView.isTracking, !scrollView.isDragging, !scrollView.isDecelerating else { return }
        store.trimSubagentWindow(subagentID)
    }

    /// The transcript left the screen: it holds nothing, and what it brought back goes to disk.
    func closed() {
        store.holdSubagentWindow(subagentID, by: self, false)
        // A reader's window closes first: the shown rows and the newer disk go under the older
        // spill (the trim waits while a window is in place), then the newest rows trim as usual.
        if !store.subagentShowsNewest(subagentID) {
            let store = store, id = subagentID
            Task { @MainActor in
                // (A move refused while an older page landed is asked again once it has.)
                for _ in 0 ..< 3 where !store.subagentShowsNewest(id) { await store.showNewestSubagentItemsNow(id) }
                if store.subagentOverWindow(id) { store.trimSubagentWindow(id) }
            }
            return
        }
        if store.subagentOverWindow(subagentID) { store.trimSubagentWindow(subagentID) }
    }

    /// The pill's count: rows after the newest one the reader saw before leaving the end, cleared
    /// back on it (once a jump has landed).
    private func countUnseen() {
        guard unseen.update(rows: rows(), following: follow.follows && !jumping) else { return }
        newRows.count = unseen.count
    }

    /// The pill's tap: the end, followed again. The slide is the chat's Jump to Bottom (a long way
    /// cuts to one screen short first, then slides the last screen); with Reduce Motion it lands at
    /// once.
    func jumpToEnd() { jumpToEnd(tries: 3) }

    private func jumpToEnd(tries: Int) {
        // A reader's window hides the end (L7): the newest rows show first, then the slide.
        if tries > 0, list.showNewestSubagentRows(then: { [weak self] in self?.jumpToEnd(tries: tries - 1) }) { return }
        let scrollView = list.collectionView
        // A fling still moving the page would carry it past the jump's target.
        scrollView.haltScrollMomentum()
        let slides = !reducesMotion()
        jumping = slides
        follow.follows = true
        scrollView.layoutIfNeeded()
        let target = bottomOffset
        guard slides, abs(target - scrollView.contentOffset.y) > 0.5 else {
            jumping = false
            scrollView.contentOffset.y = target
            syncFollowing()
            list.readerMoved()
            return
        }
        let screen = scrollView.bounds.height
        if target - scrollView.contentOffset.y > screen * 1.5 {
            // Sliding across pages not drawn yet showed blank bands: cut, with no implicit animation.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            scrollView.contentOffset.y = target - screen
            scrollView.layoutIfNeeded()
            CATransaction.commit()
        }
        UIView.animate(springDuration: 0.4, bounce: 0) {
            scrollView.contentOffset.y = target
        } completion: { [weak self] _ in
            guard let self else { return }
            self.jumping = false
            self.syncFollowing()
            // Rows that landed during the slide grew the end: the next pass keeps it.
            scrollView.setNeedsLayout()
            self.list.readerMoved()
        }
        // The model offset is the target: the reader's place is kept from there.
        list.readerMoved()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let collectionView = list.collectionView
        collectionView.frame = view.bounds
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.contentInsetAdjustmentBehavior = .always
        collectionView.contentInset = UIEdgeInsets(top: 16, left: 0, bottom: 16, right: 0)
        collectionView.alwaysBounceVertical = true
        view.addSubview(collectionView)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        list.boundsMayHaveChanged()
    }

    private var bottomOffset: CGFloat {
        let scrollView = list.collectionView
        return max(-scrollView.adjustedContentInset.top,
                   scrollView.contentSize.height + scrollView.adjustedContentInset.bottom - scrollView.bounds.height)
    }

    private var topOffset: CGFloat { -list.collectionView.adjustedContentInset.top }

    /// On the end: at the bottom of the rows shown, and they end at the newest row (a reader's
    /// window's bottom is not the end).
    private var onEnd: Bool {
        list.collectionView.contentOffset.y >= bottomOffset - Self.endBand && store.subagentShowsNewest(subagentID)
    }

    /// After each layout pass of the list: the opening place once, then the end while followed.
    private func laidOut() {
        let scrollView = list.collectionView
        guard scrollView.bounds.height > 0, scrollView.contentSize.height > 0 else { return }
        let grew = scrollView.contentSize.height > contentHeight
        contentHeight = scrollView.contentSize.height
        // The subagent can finish with no change to `follow` (which syncs it as it changes).
        syncFollowing()
        // Under the finger nothing moves the transcript but the finger.
        guard !scrollView.isTracking, !scrollView.isDragging else { return }
        if !positioned {
            positioned = true
            scrollView.contentOffset.y = follow.follows ? bottomOffset : topOffset
            list.readerMoved()
            return
        }
        guard !scrollView.isDecelerating else { return }
        // At rest the reader's place decides whether the end is followed; while it is, the end is
        // kept exactly (rows measured after the first layout grow the content below it).
        _ = follow.changed(atEnd: onEnd, grew: grew, scrolling: false, running: running())
        if follows, !jumping, abs(scrollView.contentOffset.y - bottomOffset) > 0.5 {
            scrollView.contentOffset.y = bottomOffset
        }
        // Not inside the layout pass: the trim changes the rows this pass lays out.
        if follow.follows, store.subagentOverWindow(subagentID) {
            Task { @MainActor [weak self] in self?.trimIfResting() }
        }
        if let probe, follows {
            probe.sample(gap: max(0, scrollView.contentSize.height + scrollView.adjustedContentInset.bottom
                                      - (scrollView.contentOffset.y + scrollView.bounds.height)), grew: grew)
        }
    }

    // MARK: The reader's scroll decides whether the end is followed.

    /// The reader's finger takes the transcript: following stops this frame, so the end is never
    /// pulled back under a drag. Coming to rest within the end's band follows it again.
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        follow.follows = false
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // Only a fling's coast: under the finger, following stays off (`scrollViewWillBeginDragging`).
        guard positioned, !scrollView.isTracking, scrollView.isDecelerating else { return }
        _ = follow.changed(atEnd: onEnd, grew: false, scrolling: true, running: running())
    }
}

/// SwiftUI wrapper for `SubagentTranscriptHost`.
struct SubagentTranscriptRepresentable: UIViewControllerRepresentable {
    let store: AgentChatStore
    let subagentID: String
    var probe: FollowProbe?
    /// The "↓ N new" pill's state, drawn by the screen.
    let newRows: SubagentNewRows
    var openFile = OpenFileAction { _, _ in }
    /// A subagent row tapped in a nested-subagent card.
    let open: (String) -> Void

    func makeUIViewController(context: Context) -> SubagentTranscriptHost {
        let host = SubagentTranscriptHost(store: store, subagentID: subagentID, probe: probe, newRows: newRows)
        host.list.context.openFile = openFile
        host.list.context.openSubagent = open
        return host
    }

    func updateUIViewController(_ host: SubagentTranscriptHost, context: Context) {
        host.list.context.openFile = openFile
        host.list.context.openSubagent = open
    }

    static func dismantleUIViewController(_ host: SubagentTranscriptHost, coordinator: ()) {
        host.closed()
    }
}
#endif
