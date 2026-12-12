import AppKit
import CmuxNextDesign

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
    /// Whether a window is one of Chromium's own bubble/popup windows (`NativeWidgetMacNSWindow`, excluding `CefNSWindow` pages).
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
            self.pressed(window: event.window, hit: Self.hitView(of: event), isLeftPress: event.type == .leftMouseDown)
            return event
        }
    }

    /// `tab`'s popup closed (Chromium reported it, or cmux hid it).
    func closed(_ tab: CEFTab) {
        open[ObjectIdentifier(tab)] = nil
        stopIfIdle()
    }

    /// A press the app is about to dispatch: in `window`, on `hit` (the view AppKit gives it to). Every open popup closes
    /// unless the press is inside a Chromium bubble/popup window or a left press on that popup's own toolbar button in its pane/window.
    func pressed(window: NSWindow?, hit: NSView?, isLeftPress: Bool = true) {
        if let window, isChromiumWidget(window) { return }
        let hitAction = isLeftPress ? Self.extensionButtonActionID(for: hit) : nil
        let hitChromeTab = hitAction != nil ? Self.chromeTab(for: hit) : nil
        for entry in Array(open.values) {
            guard let tab = entry.tab, let action = tab.openExtensionPopup else { continue }
            if let hitAction, hitAction == action, let window, tab.container.window === window,
               hitChromeTab == nil || hitChromeTab === tab { continue }
            closedByPress += 1
            tab.hideExtensionPopups()
        }
        open = open.filter { $0.value.tab?.openExtensionPopup != nil }
        stopIfIdle()
    }

    /// Dismisses every tracked action popup without counting as a mouse press (e.g. app resign-active).
    func dismissAll() {
        for entry in Array(open.values) {
            guard let tab = entry.tab, tab.openExtensionPopup != nil else { continue }
            tab.hideExtensionPopups()
        }
        open = open.filter { $0.value.tab?.openExtensionPopup != nil }
        stopIfIdle()
    }

    private static func extensionButtonActionID(for hit: NSView?) -> String? {
        guard let hit else { return nil }
        return sequence(first: hit, next: \.superview).lazy.compactMap({ $0 as? ExtensionActionButton }).first?.actionID
    }

    private static func chromeTab(for hit: NSView?) -> (any BrowserTab)? {
        guard let hit else { return nil }
        return sequence(first: hit, next: \.superview).lazy.compactMap({ $0 as? BrowserChromeView }).first?.tab
    }

    /// Chromium's Views bubble/popup windows (`NativeWidgetMacNSWindow`), excluding `CefNSWindow` page windows.
    static func isChromiumWidgetWindow(_ window: NSWindow) -> Bool {
        window.isChromiumBubbleWindow
    }

    /// The view AppKit gives `event` to: the hit test of its window's frame view. `hitTest` takes a point in the view's
    /// superview's coordinates, and the frame view has none: window coordinates, as AppKit's own dispatch passes.
    private static func hitView(of event: NSEvent) -> NSView? {
        guard let frame = event.window?.contentView?.superview else { return nil }
        return frame.hitTest(event.locationInWindow)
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
