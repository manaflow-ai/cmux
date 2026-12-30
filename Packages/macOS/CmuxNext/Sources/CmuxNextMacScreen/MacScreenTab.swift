public import AppKit
import CmuxNextCompat
import CmuxNextDesign

/// One Mac Screen page tab (`MacScreenPages`): the home page, or one paired
/// Mac's screen (`MacScreenPane`), in a view of its own. No browser engine,
/// no address bar. Connect on the home page and Home on a screen swap what
/// the tab shows in place.
@MainActor
public final class MacScreenTab {
    public let key: String
    public internal(set) var record: MacScreenRecord
    public let view = MacScreenTabView()
    /// The screen; nil for the home page.
    public private(set) var pane: MacScreenPane?
    /// What the tab shows until its screen is in (the home page, or nothing).
    private var home: NSView?
    /// Reading the store for the home page (tests wait on it).
    var loading: Task<Void, Never>?

    init(key: String, record: MacScreenRecord) {
        self.key = key
        self.record = record
        view.onVisibilityChange = { [weak self] shown in
            guard let pane = self?.pane else { return }
            if shown { pane.resume() } else { pane.pause() }
        }
    }

    /// The tab's title: the Mac's name, or "Screen Sharing".
    var title: String { pane?.model.name ?? L.t("macScreen.tab.homeTitle", "Screen Sharing") }

    /// Shows the home page `home`, ending any screen.
    func showHome(_ home: NSView) {
        clear()
        self.home = home
        view.fill(with: home, focus: { [weak home] in home })
    }

    /// Shows `pane` (a record whose Mac is read), ending what showed before.
    func install(_ pane: MacScreenPane) {
        clear()
        self.pane = pane
        // Asked each time: the pane's target changes with its state (a card's button, the strip's, the screen).
        view.fill(with: pane.view, focus: { [weak pane] in pane?.focusTarget })
        if view.isShown { pane.resume() }
    }

    func rename(_ name: String) { pane?.model.name = name }

    /// The tab closed or shows something else: its session ends now.
    func clear() {
        loading?.cancel()
        loading = nil
        pane?.close()
        pane = nil
        home = nil
    }
}

/// A Mac Screen tab's content. It reports when it is shown (in a window and
/// not hidden: a pane removes the content of a tab it stops showing, and a
/// hidden workspace hides it) and gives the keyboard to the screen's input
/// surface (`focusTarget`).
public final class MacScreenTabView: NSView {
    /// The tab is shown (true) or stops showing (false).
    public var onVisibilityChange: ((Bool) -> Void)?
    public private(set) var isShown = false
    private weak var content: NSView?
    /// The view that takes the keyboard, resolved when asked (nil: the tab view itself).
    private var keyTarget: @MainActor () -> NSView? = { nil }
    private(set) var reparentCount = 0

    public init() {
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The view that takes the keyboard when the tab is focused.
    public var focusTarget: NSView { keyTarget() ?? self }

    public override var acceptsFirstResponder: Bool { true }

    func fill(with view: NSView?, focus: @escaping @MainActor () -> NSView?) {
        let hadKeyboard = window.map { window in
            (window.firstResponder as? NSView).map { $0 === self || $0.isDescendant(of: self) } ?? false
        } ?? false
        let needsMount = content !== view || (view != nil && view?.superview !== self)
        if needsMount {
            content?.removeFromSuperview()
            content = view
            if let view {
                addSubview(view)
                reparentCount += 1
            }
        }
        keyTarget = focus
        if let view {
            if view.frame != bounds { view.frame = bounds }
            if view.autoresizingMask != [.width, .height] { view.autoresizingMask = [.width, .height] }
        }
        // The tab had the keyboard (a focused tab whose screen just came in): its input surface takes it.
        if hadKeyboard, window?.firstResponder !== focusTarget {
            FocusRoute(.system, "a Mac screen tab refilled").moveKeyboard(in: window, to: focusTarget)
        }
    }

    /// The window said it is not on screen (minimized, fully covered, on another Space, the app hidden):
    /// the tab counts as hidden, so its stream ends after the pane's hidden grace like a tab switched away
    /// (Leo 2026-11-29: "also when i click away from it i hope it saves on resources and eventually reaps it?").
    /// Set only by the window's own occlusion state, so a window never ordered front (tests) still shows.
    private var occluded = false
    private let windowVisibility = WindowVisibilityObserver()

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        occluded = false
        // A window not ordered front yet reports no `.visible`: follow its changes, not its first answer.
        var first = true
        windowVisibility.observe(window) { [weak self] visible in
            defer { first = false }
            guard !first else { return }
            self?.occlusionChanged(visible: visible)
        }
        updateShown()
    }

    func occlusionChanged(visible: Bool) {
        occluded = !visible
        updateShown()
    }

    public override func viewDidHide() {
        super.viewDidHide()
        updateShown()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        updateShown()
    }

    private func updateShown() {
        let shown = window != nil && !isHiddenOrHasHiddenAncestor && !occluded
        guard shown != isShown else { return }
        isShown = shown
        onVisibilityChange?(shown)
    }
}
