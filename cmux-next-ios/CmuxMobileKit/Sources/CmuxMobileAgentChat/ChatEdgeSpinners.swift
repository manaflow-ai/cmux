#if os(iOS)
import CmuxMobileDesign
import CmuxSpinner
import SwiftUI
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

    /// Space under the top edge's line: the session line's own (`ChatNativeLayout`).
    static let noteBelow: CGFloat = 20
    /// Space between the screen's top toast and the line.
    static let noteUnderToast: CGFloat = 8
    /// Space over the screen's top toast (`BannerHost`'s own).
    static let toastTop: CGFloat = 8
    /// Space over the line: the room the screen's top toast takes at the list's top rest
    /// (``toastTop``, the toast `toast` tall, ``noteUnderToast``). The line shows only with no
    /// link, which is when the toast reads "Connecting to {Mac}…": at the top rest the toast lay
    /// exactly over the line (a pair, 2026-12-14). Kept whether or not the toast is up (it waits
    /// out the link's grace, and can be dismissed), so the toast coming or going moves no row.
    static func noteAbove(toast: CGFloat) -> CGFloat { toastTop + max(36, toast.rounded(.up)) + noteUnderToast }

    /// How tall the screen's top toast is while it reads `line` with Retry, `width` wide at text
    /// size `category`: the toast's own view (`ConnectionBanner`), laid out off screen. A fixed
    /// 36 pt was wrong at the larger sizes, where it wraps and puts Retry on a row of its own (a
    /// pair, 2026-12-14: three rows, over the line).
    static func toastHeight(_ line: String, width: CGFloat, category: UIContentSizeCategory) -> CGFloat {
        let key = "\(line)|\(width)|\(category.rawValue)"
        if let known = toastHeights[key] { return known }
        let state = ConnectionBannerState.page(line, spinner: true, id: "agentChat.connectionLine", action: (title: nil, id: "agentChat.retry"))
        let host = UIHostingController(rootView: ConnectionBanner(state, retry: {}).dynamicTypeSize(DynamicTypeSize(category) ?? .large))
        host.safeAreaRegions = []
        let height = host.sizeThatFits(in: CGSize(width: max(width, 100), height: .greatestFiniteMagnitude)).height.rounded(.up)
        if toastHeights.count > 16 { toastHeights = [:] }
        toastHeights[key] = height
        return height
    }

    private static var toastHeights: [String: CGFloat] = [:]
    /// Space left and right of the line.
    static let noteMargin: CGFloat = 24
    /// The top edge's line while older turns are on a Mac that cannot be reached
    /// (`AgentChatStore.olderNeedsMac`): the session line's type and colour, no spinner. A plain
    /// view over the list's content, as the spinners are.
    private let note = UILabel()

    /// The room the line `text` takes over the first row's gap in a list `width` wide, under a
    /// top toast `toast` tall: ``noteAbove(toast:)``, its lines, ``noteBelow``.
    func noteRoom(_ text: String, width: CGFloat, toast: CGFloat) -> CGFloat {
        Self.noteAbove(toast: toast) + noteHeight(text, width: width) + Self.noteBelow
    }

    /// The line's height: its words in its type at the text size said (``setNoteSize(_:)``), not
    /// the label's own measure. A label that follows the text size takes its type from its traits,
    /// which UIKit updates only before its next layout: measured through it, the room came out
    /// one text size behind (the fleet, 2026-12-14: the line 47 pt tall in room for 16).
    private func noteHeight(_ text: String, width: CGFloat) -> CGFloat {
        if note.text != text { note.text = text }
        if note.font != noteFont { note.font = noteFont }
        let box = CGSize(width: max(0, width - 2 * Self.noteMargin), height: .greatestFiniteMagnitude)
        return (text as NSString).boundingRect(with: box, options: [.usesLineFragmentOrigin, .usesFontLeading],
                                               attributes: [.font: noteFont], context: nil).height.rounded(.up)
    }

    /// The line's type: the session line's, at the transcript's text size.
    private var noteFont = UIFont.preferredFont(forTextStyle: .footnote)

    /// The transcript's text size is `category`: the line is measured and drawn at it from now.
    func setNoteSize(_ category: UIContentSizeCategory) {
        noteFont = .preferredFont(forTextStyle: .footnote, compatibleWith: UITraitCollection(preferredContentSizeCategory: category))
    }

    /// The line's frame in the list's content, when drawn.
    var noteFrame: CGRect? { note.isHidden ? nil : note.frame }

    /// Draws `text` ending ``noteBelow`` over `rowsTop` (where the first row's gap starts), or
    /// nothing (nil).
    func setNote(_ text: String?, rowsTop: CGFloat, in list: UIScrollView) {
        guard let text else {
            if !note.isHidden { note.isHidden = true }
            return
        }
        let width = list.bounds.width
        let height = noteHeight(text, width: width)
        if note.superview !== list { list.addSubview(note) }
        let frame = CGRect(x: Self.noteMargin, y: (rowsTop - Self.noteBelow - height).rounded(),
                           width: max(0, width - 2 * Self.noteMargin), height: height)
        UIView.performWithoutAnimation {
            if note.frame != frame { note.frame = frame }
            if note.isHidden { note.isHidden = false }
        }
    }
    /// Called when a wait on this phone reaches ``diskDelay``: the list places the spinners again.
    var onDelay: (() -> Void)?

    /// The top edge's "Load earlier messages" control: older turns can come and nothing is reading
    /// them (after Jump to top, which reads nothing above the reader, or after a page that failed
    /// while the reader rested at the top). Without it the block above the rows stayed empty and
    /// nothing loaded until the reader dragged (T113). In the spinner's place, never with it.
    private lazy var loadEarlier: UIButton = {
        var config = UIButton.Configuration.plain()
        config.title = String(localized: "mobile.agentChat.loadEarlier", bundle: .module)
        config.baseForegroundColor = .secondaryLabel
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.preferredFont(forTextStyle: .footnote)
            return outgoing
        }
        let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in self?.onLoadEarlier?() })
        button.accessibilityIdentifier = "agentChat.loadEarlier"
        button.layer.zPosition = 1
        button.isHidden = true
        return button
    }()
    /// The control was tapped: the list asks the store for the page before its first turn.
    var onLoadEarlier: (() -> Void)?

    /// The control's frame in the list's content, when drawn (tests).
    var loadEarlierFrame: CGRect? { loadEarlier.isHidden || loadEarlier.superview == nil ? nil : loadEarlier.frame }

    /// Draws the control centred on `center` (the list's content coordinates), or nothing (nil).
    func setLoadEarlier(center: CGPoint?, in list: UIScrollView) {
        guard let center else {
            if !loadEarlier.isHidden { loadEarlier.isHidden = true }
            return
        }
        if loadEarlier.superview !== list { list.addSubview(loadEarlier) }
        let width = max(0, list.bounds.width - 2 * Self.noteMargin)
        let height = max(44, loadEarlier.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height.rounded(.up))
        let frame = CGRect(x: Self.noteMargin, y: (center.y - height / 2).rounded(), width: width, height: height)
        UIView.performWithoutAnimation {
            if loadEarlier.frame != frame { loadEarlier.frame = frame }
            if loadEarlier.isHidden { loadEarlier.isHidden = false }
        }
    }

    /// Lets the list's owner tap the control as a finger would (tests).
    func tapLoadEarlier() { onLoadEarlier?() }

    init() {
        for state in [top, bottom] {
            state.view.isUserInteractionEnabled = false
            state.view.color = .tertiaryLabel
            state.view.layer.zPosition = 1
        }
        // Its type is set with its room (`noteHeight`), not by the label from its own traits.
        note.font = noteFont
        note.adjustsFontForContentSizeCategory = false
        note.textColor = .tertiaryLabel
        note.textAlignment = .center
        note.numberOfLines = 0
        note.isUserInteractionEnabled = false
        note.isHidden = true
        note.accessibilityIdentifier = "agentChat.olderNeedsMac"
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
