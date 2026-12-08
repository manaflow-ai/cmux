#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CoreFoundation

/// AppKit's display passes of windows (`-[NSWindow displayIfNeeded]`), counted for `debug.frames` in DEV and bench
/// builds (``FrameLayoutCounts``).
///
/// AppKit runs its display cycle twice in one Core Animation transaction: before Core Animation lays out and displays
/// the layers (the window's layout pass, then its display pass), and once more after. The second run has work only
/// when a view was invalidated in between, which is where a layer-backed view's `updateLayer()` runs: a view that sets
/// a property of another view there (a tint, a text color) invalidates it. AppKit then displays the window again and,
/// Core Animation's own pass being over, lays out and displays every layer of every window of the app by walking them
/// all (macOS 27.2). ``late`` counts those passes: each pass of a window beyond its first in one transaction. A pass
/// forced by hand earlier in the transaction counts as a first one too. A view that asks for layout there
/// (`needsLayout`) has the window laid out again in that second run instead: ``lateLayouts``.
///
/// A transaction ends where Core Animation commits it: after its own observer of the main run loop's wait and exit
/// (``WindowDisplayHooks``' observer runs after that one), or at a `CATransaction.flush()` on the main thread.
///
/// The rule that keeps both at zero: in `updateLayer()` a view touches its own layer only. Whatever sets a property
/// of a view runs before the window's display pass: the change itself, or `layout()`. `viewWillDraw()` is no such
/// place: AppKit sends it from the layer's display, just before `updateLayer()`.
///
/// One object, the layout guard's (``LayoutPassGuard/displayPasses``): the guard makes it and starts it with its own
/// hooks. The hooks themselves are ``WindowDisplayHooks``; they hold this object and tell it what AppKit did.
@MainActor
public final class WindowDisplayPasses {
    /// Display passes since ``install()``, every window.
    public private(set) var passes = 0
    /// Passes of a window beyond its first in one transaction.
    public private(set) var late = 0
    /// Layout passes of a window (those that laid out a view) after its display pass in the same transaction.
    public private(set) var lateLayouts = 0
    /// With ``namesLateViews``: for each late pass, the first view invalidated since its window's pass before it, as
    /// its class and up to three superview classes, then the view whose layer Core Animation was displaying when it
    /// was invalidated, the one that wrote to it (`NSImageView < SidebarIconView < WorkspaceRowView (in
    /// SidebarIconView)`), with the passes it caused; a late layout pass's name starts `layout: `. ``unnamed`` when
    /// no hooked setter saw one. At most ``namedViews`` names.
    public private(set) var lateViews: [String: Int] = [:]
    static let namedViews = 32
    static let unnamed = "(unnamed)"

    /// Whether late passes name their view (off by default; `debug.frames` `late_views: true` turns it on from its
    /// start to its stop). Only while it is on are `setNeedsDisplay:`, `setNeedsDisplayInRect:` and `setNeedsLayout:`
    /// of `NSView` and the display of a view's backing layer hooked.
    public var namesLateViews = false {
        didSet {
            guard namesLateViews != oldValue else { return }
            lateViews.removeAll()
            invalidated.removeAll()
            askedLayout.removeAll()
            displaying.removeAll()
            hookInvalidation(namesLateViews)
        }
    }

    /// The windows displayed in the current transaction.
    private var displayed: Set<ObjectIdentifier> = []
    /// With ``namesLateViews``: the first view invalidated since the last pass of a window displayed in the current
    /// transaction, by window.
    private var invalidated: [ObjectIdentifier: String] = [:]
    /// The same for the first view that asked for layout.
    private var askedLayout: [ObjectIdentifier: String] = [:]
    /// With ``namesLateViews``: the views whose backing layers are displaying now (their `updateLayer()` runs),
    /// innermost last.
    private var displaying: [String] = []
    private var unhooks: [WindowDisplayHooks.Unhook] = []
    private var isInstalled = false
    private var observer: CFRunLoopObserver?

    init() {}

    /// Starts counting (once; ``LayoutPassGuard/install()`` calls it).
    func install() {
        guard !isInstalled else { return }
        isInstalled = true
        observer = WindowDisplayHooks.install(self)
    }

    /// The main thread's transaction was committed: the next display pass of any window is a first one.
    func transactionEnded() {
        if !displayed.isEmpty { displayed.removeAll(keepingCapacity: true) }
        if !invalidated.isEmpty { invalidated.removeAll(keepingCapacity: true) }
        if !askedLayout.isEmpty { askedLayout.removeAll(keepingCapacity: true) }
    }

    /// `window` is about to be displayed (`-[NSWindow displayIfNeeded]`).
    func willDisplay(_ window: NSWindow) {
        passes &+= 1
        let id = ObjectIdentifier(window)
        guard !displayed.insert(id).inserted else { return }
        late &+= 1
        if namesLateViews { name(invalidated.removeValue(forKey: id) ?? Self.unnamed) }
    }

    /// A layout pass of `window` that laid out a view ended (``LayoutPassGuard``): a late one when the window was
    /// already displayed in this transaction.
    func laidOut(_ window: NSWindow) {
        let id = ObjectIdentifier(window)
        guard displayed.contains(id) else { return }
        lateLayouts &+= 1
        if namesLateViews { name("layout: " + (askedLayout.removeValue(forKey: id) ?? Self.unnamed)) }
    }

    private func name(_ view: String) {
        if lateViews[view] != nil || lateViews.count < Self.namedViews { lateViews[view, default: 0] += 1 }
    }

    /// `view` asked for display (or for layout): the first to, since the last pass of its window in this
    /// transaction, is the one a late pass names.
    func invalidates(_ view: NSView, layout: Bool) {
        guard let window = view.window else { return }
        let id = ObjectIdentifier(window)
        guard displayed.contains(id), (layout ? askedLayout[id] : invalidated[id]) == nil else { return }
        var names = [String(describing: type(of: view))]
        var above = view.superview
        while let parent = above, names.count < 4 {
            names.append(String(describing: type(of: parent)))
            above = parent.superview
        }
        let name = names.joined(separator: " < ") + (displaying.last.map { " (in \($0))" } ?? "")
        if layout { askedLayout[id] = name } else { invalidated[id] = name }
    }

    private func hookInvalidation(_ on: Bool) {
        WindowDisplayHooks.remove(unhooks)
        unhooks = on ? WindowDisplayHooks.hookInvalidation(self) : []
    }

    /// `view`: the class of the view whose backing layer displays now.
    func layerWillDisplay(_ view: String) {
        displaying.append(view)
    }

    func layerDidDisplay() {
        if !displaying.isEmpty { displaying.removeLast() }
    }
}
#endif
