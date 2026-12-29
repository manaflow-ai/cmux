import AppKit
import CmuxNextDesign
import CmuxNextWakeups

/// The notice at the bottom of the page (the WebKit fallback when Chromium cannot start, a crashed page,
/// an added extension): the app's shared toast (``CmuxToastView``) with one line of text, an optional
/// action and a close button, in the toast style the person picked (Lawrence 2026-11-13: one style, picked
/// in the Toast Playground, for every toast). It belongs to its tab's page, not the window, so the chrome
/// places it (`PageFloatingOverlays`); it never takes focus. It ends on its own after ``shownDuration``
/// (manaflow-ai/cmux#73296: the WebKit fallback notice stayed until closed); the pointer on it holds it, and
/// leaving starts its full time again, as every app toast does (``CmuxToastCenter/setHovered(_:_:)``).
final class BrowserNoticeView: NSView, CmuxToastStyleFollowing, PageOverlayPresence {
    /// How long a notice that only informs shows.
    static let informationalDuration: Duration = .seconds(5)
    /// How long a notice with an action button shows (a blocked download's Site settings): reading it and
    /// reaching for the button takes longer, but the offer goes stale, so it still ends on its own.
    static let actionDuration: Duration = .seconds(10)

    var onClose: (() -> Void)?
    /// Runs when the notice's time ends; the chrome then fades it as the close button does.
    var onTimeout: (() -> Void)?
    /// The notice's one action (a button before the close button), if any.
    var action: (title: String, run: () -> Void)? {
        didSet { rebuild() }
    }
    /// Set while the close animation runs; a new notice then gets a new view.
    var isDismissing = false
    var text: String = "" {
        didSet {
            guard text != oldValue else { return }
            setAccessibilityLabel(text)
            rebuild()
        }
    }
    struct ToastKey: Equatable {
        let text: String
        let actionTitle: String?
        let style: CmuxToastStyle
    }

    /// The toast the notice draws, rebuilt when its text, action or the picked style changes.
    private(set) var toastView: CmuxToastView?
    /// State key of `toastView`, used to skip redundant teardowns when action/style updates produce an identical toast.
    private(set) var appliedToastKey: ToastKey?
    private let styles: CmuxToastStyleStore
    private let timer: DemandTimer
    /// The pointer is on the notice, as last reported: its time still runs, and when it is up the pointer is found
    /// again (`timeUp(start:)`); still on it, the notice gets its full time again.
    private(set) var isHeld = false
    /// Counts the timer's starts: a time-up from a replaced start does nothing.
    private var timerStart = 0
    /// Whether the pointer is on the notice now, computed again from where it is (not the last report); tests
    /// answer for a pointer they cannot move.
    var pointerIsOn: (BrowserNoticeView) -> Bool = { notice in
        PointerHover.refresh(in: notice.window)
        return notice.toastView?.isHovered == true
    }
    /// Its page is off screen (another tab shows, the pane hid): its time waits, and starts over in full when
    /// it shows again (``PageFloatingOverlays`` reports it).
    private(set) var isParked = false

    /// How long this notice shows: longer when it has an action.
    var shownDuration: Duration { action == nil ? Self.informationalDuration : Self.actionDuration }
    /// Whether the notice's time is running (tests, diagnostics).
    var isTimerRunning: Bool { timer.isScheduled }

    /// - Parameters:
    ///   - styles: The picked toast style (the shared center's), followed while the notice shows.
    ///   - clock: The clock its time runs on; tests inject a manual one.
    init(styles: CmuxToastStyleStore = CmuxToastCenter.shared.styles, clock: any Clock<Duration> = ContinuousClock()) {
        self.styles = styles
        timer = DemandTimer(owner: "browser.notice", clock: clock)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        styles.follow(self)
        rebuild()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func toastStyleDidChange(_ style: CmuxToastStyle) { rebuild() }

    /// It stays until it is closed or its condition ends (a tab that waits for Chromium): no time of its own.
    var stays = false

    /// Starts the notice's full time over (shown, replaced, or the pointer left it). It runs while the pointer is
    /// on it too: when it ends, the pointer is found again (`timeUp(start:)`), since an exit during a drag never comes.
    func restartTimer() {
        guard !isParked, !stays else { return timer.cancel() }
        timerStart += 1
        let start = timerStart
        timer.schedule(after: shownDuration, reason: "browser notice timeout") { @MainActor [weak self] in
            self?.timeUp(start: start)
        }
    }

    /// Its time ended: it goes, unless the pointer is on it now (computed again, not the last report); then it
    /// gets its full time again.
    private func timeUp(start: Int) {
        // A start since replaced this one (an exit restarted the full time while this fire hopped here) decides.
        guard start == timerStart else { return }
        if isHeld {
            if pointerIsOn(self) { return restartTimer() }
            isHeld = false
        }
        timer.cancel()
        onTimeout?()
    }

    /// Stops the notice's time (it is closing, or parked while its tab is hidden).
    func stopTimer() { timer.cancel() }

    func pageOverlayOnScreenChanged(_ onScreen: Bool) {
        isParked = !onScreen
        if onScreen, !isDismissing { restartTimer() } else { timer.cancel() }
    }

    /// The pointer came onto or left the notice: on it, the notice holds; off it, its full time starts again.
    func pointerChanged(_ hovering: Bool) {
        guard hovering != isHeld else { return }
        isHeld = hovering
        if !hovering, !isDismissing { restartTimer() }
    }

    private func rebuild() {
        let key = ToastKey(text: text, actionTitle: action?.title, style: styles.style)
        if toastView != nil, appliedToastKey == key { return }
        appliedToastKey = key
        // The old toast goes with whatever hover it had: no exit will come from it, so the hold ends here.
        if toastView != nil, isHeld { pointerChanged(false) }
        toastView?.removeFromSuperview()
        let toast = CmuxToast(id: "browser.notice", message: text, action: action.map { CmuxToast.Action(title: $0.title) },
                              duration: CmuxToast.untilClosed)
        let view = CmuxToastView(toast: toast, style: styles.style)
        // On the page's floating overlay, not the window's toast panel: the glass samples the page.
        view.surface?.samplesBehindWindow = false
        view.onAction = { [weak self] in self?.action?.run() }
        view.onClose = { [weak self] in self?.onClose?() }
        view.onHover = { [weak self] hovering in self?.pointerChanged(hovering) }
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        toastView = view
        // A toast swapped in under a still pointer gets no enter event: compute its hover now that it is placed.
        if let window {
            layoutSubtreeIfNeeded()
            PointerHover.refresh(in: window)
        }
    }

    /// This view's tree with each frame and any label text (diagnostics:
    /// a pill drawn without its text, cx-whr7).
    var layoutReport: [String] {
        var rows: [String] = []
        func visit(_ view: NSView, _ depth: Int) {
            let text = (view as? any ShownText).map { " \"\($0.stringValue)\" intrinsic=\($0.intrinsicContentSize.width)" } ?? ""
            rows.append(String(repeating: " ", count: depth) + "\(type(of: view)) \(view.frame)\(view.isHidden ? " hidden" : "")\(text)")
            view.subviews.forEach { visit($0, depth + 1) }
        }
        visit(self, 0)
        return rows
    }
}
