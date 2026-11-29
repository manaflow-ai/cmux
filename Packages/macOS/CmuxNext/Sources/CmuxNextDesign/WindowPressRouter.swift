public import AppKit
import CmuxNextDesignTokens

/// The app's key state a press reads: `NSApp`'s, or a test's (test windows are never key).
public struct AppKeyState {
    /// The app's key window.
    public var keyWindow: NSWindow?
    /// The app's main window.
    public var mainWindow: NSWindow?
    /// Whether the app is the active app.
    public var isActive: Bool
    /// Whether a modal session runs.
    public var isModal: Bool

    /// A key state with these values.
    public init(keyWindow: NSWindow?, mainWindow: NSWindow?, isActive: Bool, isModal: Bool) {
        self.keyWindow = keyWindow
        self.mainWindow = mainWindow
        self.isActive = isActive
        self.isModal = isModal
    }
}

/// A view whose press acts without moving the key or the focus: a split divider, a column or row edge, the
/// sidebar's resize edge, and a sidebar row or rail mark whose press shows another workspace. Chrome's splitters
/// (views' `ResizeArea`, the DevTools and side panel splits) are not focusable: a press there starts the drag, and the
/// focused web content keeps the focus. Chrome's tab strip and its page are in one `NSWindow`, which stays key through
/// a tab click: the click only shows the other tab's view (`RenderWidgetHostViewMac::ShowWithVisibility`,
/// content/browser/renderer_host/render_widget_host_view_mac.mm).
@MainActor
public protocol KeyNeutralPressTarget: NSView {
    /// Whether `press` acts without moving the key. A view all of whose presses do (a divider) keeps the default.
    ///
    /// - Parameter press: The left mouse-down, not delivered yet.
    /// - Parameter hit: The view under the press: this view or a view inside it.
    /// - Returns: `true` when the press goes straight to this view and no window changes key; `false` when the press
    ///   takes the window's usual path (``FirstClickPolicy``, then AppKit).
    func keepsKey(for press: NSEvent, on hit: NSView) -> Bool
}

public extension KeyNeutralPressTarget {
    /// Every press on this view acts without moving the key.
    func keepsKey(for press: NSEvent, on hit: NSView) -> Bool { true }
}

/// What a window does with a press before AppKit gets it, for a window's `sendEvent(_:)`.
///
/// A left press that a ``KeyNeutralPressTarget`` keeps the key for (``KeyNeutralPressTarget/keepsKey(for:on:)``), while a
/// page of this window (a Chromium page, its DevTools or popup) holds the key, goes straight to that view, and so do
/// its drags and its release: nothing changes key, and the page keeps the focus. ``FirstClickPolicy`` made the window
/// key before such a press; for a divider that key change was the press's whole cost:
/// `-[NSThemeFrame _windowChangedKeyState]` redrew every control of the window, 101 view layouts and an 18.9 ms frame on
/// the drag's first refresh (RESIZE P0 7, px-col-drag-2-s1r, cmux21 120 Hz). For a sidebar row that shows another
/// workspace it put the switch's frame 14.8 to 18.2 ms behind the same switch by its key at p50 (SPACE SWITCH 4, hold
/// l1, aws-m4pro-8 120 Hz, 2 rounds: the press was 10.23 ms old when the switch started, against 2.7 to 3.0 ms with no
/// key change, and the key change's layout and draw landed in the
/// switch's frame); the switch gives the keyboard to the new workspace's content in the same turn, so the window was
/// key for nothing. In Chrome the page, the splitter and the tab strip share one window, which stays key.
///
/// Any other press while this window's Chromium page, a panel or no window holds the key acts at once
/// (``FirstClickPolicy``): made key first, AppKit gives the press to the view under it instead of spending it on making
/// the window key. A first click into a window of an inactive app, or behind another main window, keeps AppKit's rule:
/// the window activates, and a divider takes the first mouse, as Chrome's content view does.
///
/// ```swift
/// override func sendEvent(_ event: NSEvent) {
///     if presses.willSend(event, in: self) { return }
///     super.sendEvent(event)
/// }
/// ```
@MainActor
public final class WindowPressRouter {
    /// The app's key state (`NSApp`); a seam for tests.
    public var appKeyState: () -> AppKeyState = {
        AppKeyState(keyWindow: NSApp.keyWindow, mainWindow: NSApp.mainWindow, isActive: NSApp.isActive, isModal: NSApp.modalWindow != nil)
    }
    /// Makes the window key before a press that acts at once; a seam for tests.
    public var makeKey: (NSWindow) -> Void = { $0.makeKey() }

    /// The key-neutral view that took a press, until its release; `nil` once the view is freed.
    private weak var pressed: NSView?
    /// The rule's state (cmux-design-core `window::press::KeyNeutralState`): the pressed view's id, and whether a press
    /// this router took is down, until its release. Kept apart from ``pressed``: AppKit never got that press, so its
    /// mouse-down view is an earlier press's view (a terminal). If the divider leaves the window mid-drag (a socket or
    /// an agent closes its pane), the rest of the press must not fall through to that view.
    private var state = KeyNeutralState()

    /// Makes the router.
    public init() {}

    /// Runs before `window` sends `event` on.
    ///
    /// - Parameter event: The event `window.sendEvent(_:)` got.
    /// - Parameter window: The window the event is for.
    /// - Returns: Whether the event was delivered here; the window then does not send it on.
    public func willSend(_ event: NSEvent, in window: NSWindow) -> Bool {
        let app = appKeyState()
        if routesKeyNeutral(event, in: window, app) { return true }
        if FirstClickPolicy().takesFirstClick(event, in: window, keyWindow: app.keyWindow, mainWindow: app.mainWindow,
                                              appIsActive: app.isActive, appIsModal: app.isModal) { makeKey(window) }
        return false
    }

    /// Gives a key-neutral press, its drags, force-click stages and release to the pressed view; `false` for any other event,
    /// and for a press its view does not keep the key for. The rule is cmux-design-core's (`window.keyNeutralStep`):
    /// once the router took a press it keeps every left drag, force-click stage and the release until that release,
    /// and gives them to the view only while it is still in `window`.
    private func routesKeyNeutral(_ event: NSEvent, in window: NSWindow, _ app: AppKeyState) -> Bool {
        // The rule answers "not routed" with no change for every other type: those never leave Swift.
        guard [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .pressure].contains(event.type) else { return false }
        var target: (any KeyNeutralPressTarget)?
        var facts = KeyNeutralFacts(appIsActive: app.isActive, appIsModal: app.isModal, window: Self.id(window),
                                    windowIsKey: window.isKeyWindow, windowHasAttachedSheet: window.attachedSheet != nil)
        if event.type == .leftMouseDown {
            pressed = nil
            if let keyWindow = app.keyWindow {
                facts.keyWindow = Self.id(keyWindow)
                facts.keyWindowHasSheetParent = keyWindow.sheetParent != nil
                facts.keyWindowIsPage = keyWindow !== window && isPage(keyWindow, of: window)
            }
            // The hit test only for a press the rule can route (a page of this window holds the key).
            if facts.keyWindowIsPage, let hit = window.contentView?.hitTest(event.locationInWindow),
               let view = sequence(first: hit, next: \.superview).first(where: { $0 is any KeyNeutralPressTarget }) as? any KeyNeutralPressTarget,
               view.keepsKey(for: event, on: hit) {
                target = view
                facts.target = Self.id(view)
            }
        }
        let live = livePressed(in: window)
        let reply: KeyNeutralReply = DesignCore().value("window.keyNeutralStep", KeyNeutralRequest(
            state: state, kind: event.type.pressKind, facts: facts, pressedIsLive: live != nil),
            else: KeyNeutralReply(state: state, routed: false, deliverTo: nil))
        state = reply.state
        guard reply.routed else { return false }
        switch event.type {
        case .leftMouseDown:
            pressed = target
            if let target, reply.deliverTo == Self.id(target) { target.mouseDown(with: event) }
        case .leftMouseDragged:
            if let live, reply.deliverTo == Self.id(live) { live.mouseDragged(with: event) }
        case .leftMouseUp:
            pressed = nil
            if let live, reply.deliverTo == Self.id(live) { live.mouseUp(with: event) }
        default: // a force click's stages belong to its press, not to the view AppKit pressed last
            if let live, reply.deliverTo == Self.id(live) { live.pressureChange(with: event) }
        }
        return true
    }

    /// The pressed view while it is still in `window`.
    private func livePressed(in window: NSWindow) -> NSView? {
        guard let pressed, pressed.window === window else { return nil }
        return pressed
    }

    /// Whether `keyWindow` is a page of `window`: a page window (``WindowOverlayHost/isPageWindow(_:)``: Chromium's page,
    /// a remote browser popup) under it, or a window a page opens over itself (DevTools, a page popup), with every window
    /// between it and `window` a page window. A key-capable panel of the window (the group-editor bubble, the screenshot
    /// section overlay) is not: it dismisses when it loses the key, so a divider press closes it as before. The walk is
    /// cmux-design-core's (`window.isPage`); this reads the key window's parent chain.
    private func isPage(_ keyWindow: NSWindow, of window: NSWindow) -> Bool {
        let chain = sequence(first: keyWindow, next: \.parent).prefix { $0 !== window }.map { link in
            ChainWindow(id: Self.id(link), isPage: WindowOverlayHost.isPageWindow(link), parent: link.parent.map(Self.id))
        }
        return DesignCore().value("window.isPage", IsPageRequest(keyWindow: Self.id(keyWindow), window: Self.id(window), chain: Array(chain)), else: false)
    }

    /// A window's or view's id for the rules: its object identity.
    static func id(_ object: AnyObject) -> UInt64 {
        UInt64(UInt(bitPattern: ObjectIdentifier(object)))
    }
}

// MARK: The ops' shapes (cmux-design-core `window::press`)

extension WindowPressRouter {
    struct KeyNeutralState: Codable {
        var pressed: UInt64?
        var claimed = false
    }

    struct KeyNeutralFacts: Encodable {
        var appIsActive: Bool
        var appIsModal: Bool
        var window: UInt64
        var windowIsKey: Bool
        var windowHasAttachedSheet: Bool
        var keyWindow: UInt64?
        var keyWindowHasSheetParent = false
        var keyWindowIsPage = false
        var target: UInt64?
    }

    struct KeyNeutralRequest: Encodable {
        var state: KeyNeutralState
        var kind: String
        var facts: KeyNeutralFacts
        var pressedIsLive: Bool
    }

    struct KeyNeutralReply: Decodable {
        var state: KeyNeutralState
        var routed: Bool
        var deliverTo: UInt64?
    }

    struct ChainWindow: Encodable {
        var id: UInt64
        var isPage: Bool
        var parent: UInt64?
    }

    struct IsPageRequest: Encodable {
        var keyWindow: UInt64
        var window: UInt64
        var chain: [ChainWindow]
    }
}

extension NSEvent.EventType {
    /// The type as cmux-design-core's rules name it (`window::EventKind`; any other type reads as `other`).
    var pressKind: String {
        switch self {
        case .leftMouseDown: "leftMouseDown"
        case .leftMouseDragged: "leftMouseDragged"
        case .leftMouseUp: "leftMouseUp"
        case .rightMouseDown: "rightMouseDown"
        case .otherMouseDown: "otherMouseDown"
        case .pressure: "pressure"
        default: "other"
        }
    }
}
