import AppKit

/// Closes an extension's action popup on a press outside it, as Chrome does (CMUX-1271).
///
/// Chrome closes an action popup (`ExtensionPopup`) when the browser window it hangs from becomes active again:
/// `ExtensionPopup::OnWidgetActivationChanged` closes it when its anchor widget activates, which is what a press in the
/// page, the toolbar or the tab strip does. In cmux the anchor widget is the page's Chromium window. While a page was a
/// child window of its own, a press in the page made that window key and the popup closed. With in-tree pages (fork API
/// 39, cmux#47146) the page's view is in the cmux window and its Chromium window is headless: the fork never makes it key
/// or active (the fork's audit rows K1 to K5), so no press ever activated the anchor and the popup stayed open until the
/// tab changed. A press in cmux's own chrome (toolbar, sidebar, another pane) never activated it in either mode.
///
/// So cmux closes the popups itself: while one is open, a local event monitor sees every press the app dispatches, and a
/// press outside the popup closes it (``closes(pressIn:hit:isChromiumWidget:)``). The monitor exists only while a popup is
/// open; nothing polls.
@MainActor
final class CEFExtensionPopupDismissal {
    /// The tabs with an open action popup (`CEFTab.openExtensionPopup`).
    private var open: [ObjectIdentifier: WeakTab] = [:]
    private var monitor: Any?
    /// Presses that closed a popup (`debug.cef`).
    private(set) var closedByPress = 0
    /// Installs and removes the event monitor (a test passes its own and sends presses through ``pressed(window:hit:)``).
    private let addMonitor: (@escaping (NSEvent) -> NSEvent?) -> Any?
    private let removeMonitor: (Any) -> Void
    /// Whether a window is one of Chromium's own (Views) windows: the popup itself, or a bubble or menu of Chromium.
    private let isChromiumWidget: @MainActor (NSWindow) -> Bool

    private struct WeakTab { weak var tab: CEFTab? }

    init(addMonitor: @escaping (@escaping (NSEvent) -> NSEvent?) -> Any? = {
             NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown], handler: $0)
         },
         removeMonitor: @escaping (Any) -> Void = { NSEvent.removeMonitor($0) },
         isChromiumWidget: (@MainActor (NSWindow) -> Bool)? = nil) {
        self.addMonitor = addMonitor
        self.removeMonitor = removeMonitor
        self.isChromiumWidget = isChromiumWidget ?? { Self.isChromiumWidgetWindow($0) }
    }

    /// `tab` opened an action popup.
    func opened(_ tab: CEFTab) {
        open[ObjectIdentifier(tab)] = WeakTab(tab: tab)
        guard monitor == nil else { return }
        monitor = addMonitor { [weak self] event in
            guard let self else { return event }
            self.pressed(window: event.window, hit: Self.hitView(of: event))
            return event
        }
    }

    /// `tab`'s popup closed (Chromium reported it, or cmux hid it).
    func closed(_ tab: CEFTab) {
        open[ObjectIdentifier(tab)] = nil
        stopIfIdle()
    }

    /// A press the app is about to dispatch: in `window`, on `hit` (the view AppKit gives it to). Every open popup closes
    /// unless the press is inside one of Chromium's own windows or on an extension's toolbar button.
    func pressed(window: NSWindow?, hit: NSView?) {
        guard Self.closes(pressIn: window, hit: hit, isChromiumWidget: isChromiumWidget) else { return }
        for entry in Array(open.values) {
            guard let tab = entry.tab, tab.openExtensionPopup != nil else { continue }
            closedByPress += 1
            tab.hideExtensionPopups()
        }
        open = open.filter { $0.value.tab?.openExtensionPopup != nil }
        stopIfIdle()
    }

    /// Whether a press in `window` on `hit` closes the open action popups. Not for a press in one of Chromium's own
    /// windows (the popup itself, its menus, a Chromium bubble), nor on an extension's toolbar button: the button's own
    /// action toggles its popup (Chrome's `ExtensionActionViewController` hides a showing popup), and closing first
    /// would open it again. Every other press is outside: the page, cmux's toolbar and sidebar, another pane, another
    /// cmux window.
    static func closes(pressIn window: NSWindow?, hit: NSView?,
                       isChromiumWidget: @MainActor (NSWindow) -> Bool) -> Bool {
        if let window, isChromiumWidget(window) { return false }
        if let hit, sequence(first: hit, next: \.superview).contains(where: { $0 is ExtensionActionButton }) { return false }
        return true
    }

    /// Chromium's Views windows (`NativeWidgetMacNSWindow` and its subclasses).
    static func isChromiumWidgetWindow(_ window: NSWindow) -> Bool {
        guard let widget = NSClassFromString("NativeWidgetMacNSWindow") else { return false }
        return window.isKind(of: widget)
    }

    /// The view AppKit gives `event` to: the hit test of its window's frame view.
    private static func hitView(of event: NSEvent) -> NSView? {
        guard let frame = event.window?.contentView?.superview else { return nil }
        return frame.hitTest(frame.convert(event.locationInWindow, from: nil))
    }

    private func stopIfIdle() {
        open = open.filter { $0.value.tab != nil }
        guard open.isEmpty, let monitor else { return }
        removeMonitor(monitor)
        self.monitor = nil
    }

    /// Whether the monitor is installed (tests).
    var isMonitoring: Bool { monitor != nil }
}
