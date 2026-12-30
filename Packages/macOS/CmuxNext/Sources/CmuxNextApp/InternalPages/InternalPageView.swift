import CmuxNextFilePages
import AppKit
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextLayout
import CmuxNextPages

/// A native page's content whose keyboard goes to a view inside it (a Mac
/// Screen tab's input surface), not to the content view itself.
@MainActor
protocol InternalPageFocusing: NSView {
    var focusTarget: NSView { get }
}

/// A page tab's content: the provider's view filling the pane, under the
/// provider's optional native bar (``InternalPageProvider/makeTopBar(for:)``,
/// the Markdown omnibar), or above it with `browser.toolbarPosition` bottom. `content` is always the provider's view, so code
/// that looks for the page (`content as? PageWebView`) finds it with or without
/// a bar. The pane focuses `focusTarget` when the tab gets the keyboard; a
/// click inside the page moves the responder within it as usual.
final class InternalPageView: TitleRowHostView, PaneKeyResizeHeld {
    let key: String
    let page: InternalPageID
    var holdsInKeyResize: Bool { page == .homeDock || page == .homeTab } // THE ONE STATED EXCEPTION to "pane content follows its pane in a key resize": the measured reason and the work that ends it are at `PaneKeyResizeHeld`
    let content: NSView
    /// The native bar above the content (below it, ``toolbarPosition``); it sets its own height.
    let topBar: NSView?
    /// The edge `topBar` sits on (`browser.toolbarPosition`); the pane sets it.
    var toolbarPosition: ToolbarPosition = .top {
        didSet { if toolbarPosition != oldValue { barEdge.activate(toolbarPosition); (topBar as? MarkdownOmnibarBar)?.toolbar.sitsAtTop = toolbarPosition == .top; needsLayout = true } }
    }
    /// The constraints that put `topBar` above or below the content; one set is active.
    private let barEdge = ToolbarEdgeConstraints()
    /// The page across the view, or outside the window while a paint hold has it drawn unseen (`PanePaintHoldPagePlacing`).
    private(set) lazy var pagePlacement = PageUnseenPlacement(content, in: self)

    init(key: String, page: InternalPageID, content: NSView, topBar: NSView? = nil) {
        self.key = key
        self.page = page
        self.content = content
        self.topBar = topBar
        super.init(frame: .zero)
        content.translatesAutoresizingMaskIntoConstraints = false; content.autoresizingMask = [] // pinned below. A page from the spare pool carries its parking's mask: with it AppKit grew the page by the pane's size when this view, still out of a window, got its frame, and the page laid out for twice the pane's width first (Settings' detail column far to the right for a frame)
        addSubview(content)
        if let topBar {
            topBar.translatesAutoresizingMaskIntoConstraints = false
            addSubview(topBar)
            NSLayoutConstraint.activate([
                topBar.leadingAnchor.constraint(equalTo: leadingAnchor),
                topBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            ])
            barEdge.top = [
                topBar.topAnchor.constraint(equalTo: topAnchor),
                content.topAnchor.constraint(equalTo: topBar.bottomAnchor),
                content.bottomAnchor.constraint(equalTo: bottomAnchor),
            ]
            barEdge.bottom = [
                content.topAnchor.constraint(equalTo: topAnchor),
                content.bottomAnchor.constraint(equalTo: topBar.topAnchor),
                topBar.bottomAnchor.constraint(equalTo: bottomAnchor),
            ]
            barEdge.activate(toolbarPosition)
        } else {
            NSLayoutConstraint.activate([
                content.topAnchor.constraint(equalTo: topAnchor),
                content.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
        _ = pagePlacement
        setAccessibilityIdentifier("cmux.page.\(page.rawValue)")
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override func layout() { pagePlacement.layOutByEngine(); PageWebView.clipChromiumFrame(of: content, in: self); super.layout() } // a page out of sight for a hold that fell back to WebKit is back in place; Chrome's frame line, clipped

    /// The view that takes the keyboard when the tab is focused: a native
    /// page's primary input (the docked Home's message box), a React page's
    /// web content itself, so typing reaches the page without a click first,
    /// or the view a native page names (``InternalPageFocusing``).
    var focusTarget: NSView {
        if let input = (content as? any PrimaryInputTarget)?.primaryInputView { return input }
        if let page = PageWebView.shown(in: content) { return page.focusView }
        return (content as? any InternalPageFocusing)?.focusTarget ?? content
    }

    override var acceptsFirstResponder: Bool { false }

    /// Times the page came on screen (unparked, into a window) or changed theme: its hover picture's staleness (``PageTabPictures``).
    private(set) var shownGeneration = 0
    override func viewDidUnhide() { super.viewDidUnhide(); shownGeneration += 1; (content as? PageWebView)?.drawn.cameOnScreen(in: self) }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window != nil { shownGeneration += 1; (content as? PageWebView)?.drawn.cameOnScreen(in: self) } }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); shownGeneration += 1 }

    /// Runs Go Back (true) or Go Forward (false): the mouse side buttons and a
    /// swipe over the page (history.md 4.2b). Set by the page's host.
    var navigate: ((Bool) -> Void)?

    /// Buttons 4 and 5 (AppKit numbers 3 and 4): Back and Forward, as in a browser.
    override func otherMouseUp(with event: NSEvent) {
        guard let navigate, event.buttonNumber == 3 || event.buttonNumber == 4 else { return super.otherMouseUp(with: event) }
        navigate(event.buttonNumber == 3)
    }

    /// A swipe to the right is Back, to the left Forward (WebKit's rule).
    override func swipe(with event: NSEvent) {
        guard let navigate, event.deltaX != 0 else { return super.swipe(with: event) }
        navigate(event.deltaX > 0)
    }
}

/// The bar's field for the pane's tab row (``OmnibarPlacement/compact``): the Markdown omnibar's, as a browser tab's.
extension InternalPageView { var tabRowField: (any PaneTabRowFieldHosting)? { (topBar as? MarkdownOmnibarBar)?.toolbar } }
extension InternalPageView: ToolbarEdgeHosting { var showsToolbarRow: Bool { topBar.map { !$0.isHidden } ?? false } }
extension InternalPageView { var meetsTabStrip: Bool { get { (topBar as? MarkdownOmnibarBar)?.toolbar.meetsTabStrip ?? false } set { (topBar as? MarkdownOmnibarBar)?.toolbar.meetsTabStrip = newValue } } }

/// A two-finger swipe over the page (PageSwipeForwarder) runs `navigate` too.
extension InternalPageView: PageHistoryHosting, DrawnWebParkable { var drawnWebPage: PageWebView? { PageWebView.shown(in: content) } } // a swipe runs `navigate`; waits drawn off screen on a tab switch
extension InternalPageView: ChiefPanelContent { var chiefIsAnswering: Bool { (content as? any ChiefPanelContent)?.chiefIsAnswering == true }; var chiefShowsThrough: Bool { get { (content as? any ChiefPanelContent)?.chiefShowsThrough == true } set { (content as? any ChiefPanelContent)?.chiefShowsThrough = newValue } }; var chiefHeaderHeight: CGFloat { (content as? any ChiefPanelContent)?.chiefHeaderHeight ?? 0 } }
/// Its hover-card picture (``PageTabPictures``): a React page's, nothing for a native page.
extension InternalPageView: PagePictureSubject { var pictureKey: String { key }; var pictureLook: String { effectiveAppearance.name.rawValue }; var isOnScreen: Bool { window != nil && !isHiddenOrHasHiddenAncestor }; func picture(maxPixelWidth: CGFloat) async -> CGImage? {
    guard let page = PageWebView.shown(in: content) else { return nil }
    // A page on screen draws its next frame first: after a theme change its last frame is the old theme.
    if isOnScreen { await withCheckedContinuation { done in page.afterNextFrame { done.resume() } } }
    return await page.picture(maxPixelWidth: maxPixelWidth)
} }
