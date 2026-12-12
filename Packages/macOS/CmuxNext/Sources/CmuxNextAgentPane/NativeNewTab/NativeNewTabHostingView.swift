import CmuxNextDesign
public import AppKit

/// The native New Tab page in a pane tab: the AppKit ``NativeNewTabView``, plus the field the pane
/// gives the keyboard to (a focused pane makes ``fieldView`` first responder, as it does a web
/// page's field), so the keys typed after Cmd-T land in the field.
public final class NativeNewTabHostingView: NSView {
    /// The page's model: a prepared page adopts a tab's context through it.
    public let model: NativeNewTabModel?
    /// The page.
    public let page: NativeNewTabView

    /// The page's text field. AppKit makes it with the page, so it exists before the first layout.
    public var fieldView: NSView? { page.fieldView }

    /// Whether ``layout()`` has run at least once in a window so ``fieldView`` has a real non-zero
    /// frame (pre-warmed spares lay out during `warmNative()`, so they start ready on handoff).
    public private(set) var hasLaidOut = false

    /// Runs once, at the first layout in a window: the host sends the keys typed since Cmd-T to the
    /// field (the New Tab input hold).
    public var onFieldReady: (@MainActor () -> Void)?

    /// The page over `model`, filling the view.
    /// - Parameter model: The page's state.
    public init(model: NativeNewTabModel) {
        self.model = model
        page = NativeNewTabView(model: model)
        super.init(frame: page.frame)
        page.frame = bounds
        page.autoresizingMask = [.width, .height]
        addSubview(page)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Joining a window lays the page out in that window's next layout pass, where ``onFieldReady`` runs.
    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { needsLayout = true }
    }

    /// The pane focused this view before it was laid out: the field takes the keyboard, and
    /// ``onFieldReady`` runs.
    override public func layout() {
        super.layout()
        guard let window else { return }
        hasLaidOut = true
        if window.firstResponder === self { FocusRoute(.system, "new tab page laid out: its field takes the host's keys").moveKeyboard(in: window, to: page.fieldView) }
        if let ready = onFieldReady {
            onFieldReady = nil
            ready()
        }
    }
}

extension NativeNewTabHostingView {
    /// The shown native New Tab page under `view`, depth first.
    public static func shown(in view: NSView) -> NativeNewTabHostingView? {
        if let host = view as? NativeNewTabHostingView, !host.isHiddenOrHasHiddenAncestor { return host }
        for subview in view.subviews {
            if let host = shown(in: subview) { return host }
        }
        return nil
    }
}
