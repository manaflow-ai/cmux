package import AppKit
public import CmuxNextBrowserCore
package import CmuxNextBrowserAutomation
import CmuxNextWakeups
package import WebKit

/// Off-screen render windows for agent-driven WebKit tabs that no pane shows
/// (plans/cmux-next/browser-host.md, background agent tabs; ported from the
/// legacy app's `BrowserOffscreenRenderHost` `.offAllScreens` placement).
///
/// A WebKit page with no window takes no trusted input, pauses animation
/// frames (Playwright-style actionability waits for them) and returns no
/// snapshot. Before a driver call, a hidden tab's chrome moves into a
/// borderless panel that lies outside every screen, is fully transparent,
/// ignores the mouse, is ordered behind every window and can never become
/// key or main, so nothing shows and the person's focus never moves. It only
/// reports itself as key to WebKit, which derives focus, blur and `:hover`
/// from `isKeyWindow`. Window occlusion detection is off while parked, so the
/// page keeps rendering.
///
/// The chrome, not the page container, moves: when a pane shows the tab it
/// adds the chrome back to itself (`PaneContentView.show`), AppKit takes it
/// out of the render window, and the window closes. A tab that left a
/// minimized or covered window goes back to its pane (``AgentRenderHome``)
/// when that window draws again (``windowDidChangeOcclusion(_:)``, from the
/// window's delegate).
///
/// Parked render windows are bounded in count (``defaultMaxParked``, LRU) and
/// released after ``defaultIdleTimeout`` without an agent call, so long-running
/// sessions never accumulate idle off-screen panels in WindowServer. Evicting
/// or suspending a panel restores WebKit occlusion detection, closes the
/// off-screen panel, and returns a tab that left a hidden pane back to its
/// ``AgentRenderHome``; a subsequent agent call re-parks it transparently.
@MainActor
package final class AgentRenderWindows {
    /// Maximum number of concurrent off-screen render panels kept for hidden
    /// agent-driven tabs before the least recently used panel is suspended.
    package static let defaultMaxParked = 4
    /// How long an idle off-screen render panel stays alive after its last
    /// agent touch before being suspended automatically.
    package static let defaultIdleTimeout: Duration = .seconds(30)

    /// - Parameters:
    ///   - windowDraws: Whether a window draws its content; the
    ///     default reads AppKit (`NSWindow.drawsContent`). Tests pass a fixed answer.
    ///   - maxParked: Upper bound on concurrent parked render panels (clamped to at least 1).
    ///   - idleTimeout: Idle duration after which a parked panel is automatically suspended;
    ///     `nil` disables automatic idle suspension (used by tests that check occlusion alone).
    ///   - clock: Clock for idle suspension timers (injectable in tests).
    package init(windowDraws: @escaping @MainActor (NSWindow) -> Bool = { $0.drawsContent },
                 maxParked: Int = AgentRenderWindows.defaultMaxParked,
                 idleTimeout: Duration? = AgentRenderWindows.defaultIdleTimeout,
                 clock: any Clock<Duration> = ContinuousClock()) {
        self.windowDraws = windowDraws
        self.maxParked = max(1, maxParked)
        self.idleTimeout = idleTimeout
        self.clock = clock
    }

    private let windowDraws: @MainActor (NSWindow) -> Bool
    private let maxParked: Int
    private let idleTimeout: Duration?
    private let clock: any Clock<Duration>
    /// Per parked tab that left a window that did not draw: where it goes back when that window draws.
    private var returns: [String: Return] = [:]

    /// A parked chrome's way back to its pane.
    private struct Return {
        weak var chrome: NSView?
        weak var home: (any AgentRenderHome)?
        weak var window: NSWindow?
    }

    /// Playwright's default page size for a hidden driven tab, so results do
    /// not depend on the pane that last showed it.
    package static let viewport = NSSize(width: 1280, height: 800)

    private var parked: [String: AgentRenderPanel] = [:]
    /// LRU order of parked tab IDs: oldest (eviction candidate) first, most recently used last.
    private var order: [String] = []
    /// Per parked tab idle release timer.
    private var idleTimers: [String: DemandTimer] = [:]
    /// WebKit private calls (occlusion detection) for the parked pages.
    package let privateCalls = WebKitPrivateCalls()

    /// Number of off-screen render panels currently alive.
    package var parkedCount: Int { parked.count }

    /// Moves a hidden tab's `chrome` into its render window, with `webView`
    /// (a WebKit page) first responder there. A Chromium tab's content view
    /// entering a window presents the tab (its pane's Chromium window moves
    /// there and activates it). True when it moved; false when a window
    /// shows the tab (a pane, or this render window already).
    package func keepRendering(tabID: String, chrome: NSView, webView: WKWebView?) -> Bool {
        // Already parked in its own render window: refresh LRU recency and idle timer.
        if let existing = parked[tabID], chrome.window === existing {
            touch(tabID)
            return false
        }
        // A chrome its pane parked hidden (`PaneContentView+Parking`) is a
        // background tab too, and so is one in a parked workspace (hidden in
        // place, still in the window): its pane takes it back when the
        // workspace shows (`PaneContentView.viewDidUnhide`). A tab in a
        // minimized or covered window goes back when that window draws.
        guard chrome.isOffScreen(windowDraws: windowDraws) else { return false }
        // Also a parked workspace's window: its pane, shown while the window drew nothing, waits for it to draw.
        let source = chrome.window
        let home = Self.home(of: chrome)
        clearTracking(tabID: tabID)
        parked.removeValue(forKey: tabID)?.finish()
        evictIfNeeded(excluding: tabID)
        let panel = AgentRenderPanel(viewport: Self.viewport, screens: NSScreen.screens.map(\.frame), privateCalls: privateCalls)
        panel.onRelease = { [weak self, weak panel] in
            guard let self, let panel, self.parked[tabID] === panel else { return }
            self.parked[tabID] = nil
            self.returns[tabID] = nil
            self.clearTracking(tabID: tabID)
        }
        panel.park(chrome, webView: webView)
        parked[tabID] = panel
        returns[tabID] = source.map { Return(chrome: chrome, home: home, window: $0) }
        touch(tabID)
        return true
    }

    /// Suspends and releases a parked tab's off-screen render window (LRU
    /// eviction or idle timeout). Restores occlusion detection, closes the
    /// panel, and returns the chrome to its pane when it left one.
    package func suspend(tabID: String) {
        clearTracking(tabID: tabID)
        let way = returns.removeValue(forKey: tabID)
        guard let panel = parked.removeValue(forKey: tabID) else { return }
        panel.finish()
        if let chrome = way?.chrome, let home = way?.home {
            home.takeBack(chrome)
        }
    }

    /// The tab closed: its render window goes.
    package func release(tabID: String) {
        clearTracking(tabID: tabID)
        returns[tabID] = nil
        parked.removeValue(forKey: tabID)?.finish()
    }

    private func touch(_ tabID: String) {
        order.removeAll { $0 == tabID }
        order.append(tabID)
        guard let idleTimeout else { return }
        let timer = idleTimers[tabID] ?? DemandTimer(owner: "browser-host.agent-render-idle", clock: clock)
        idleTimers[tabID] = timer
        timer.schedule(after: idleTimeout, reason: "idle-suspend") { @MainActor [weak self] in
            self?.suspend(tabID: tabID)
        }
    }

    private func clearTracking(tabID: String) {
        order.removeAll { $0 == tabID }
        idleTimers.removeValue(forKey: tabID)?.cancel()
    }

    private func evictIfNeeded(excluding tabID: String) {
        while parked.count >= maxParked {
            guard let victim = order.first(where: { $0 != tabID }) ?? parked.keys.first(where: { $0 != tabID }) else { break }
            suspend(tabID: victim)
        }
    }

    /// The nearest ancestor of `chrome` that takes tabs back (a pane).
    private static func home(of chrome: NSView) -> (any AgentRenderHome)? {
        var view = chrome.superview
        while let current = view {
            if let home = current as? any AgentRenderHome { return home }
            view = current.superview
        }
        return nil
    }

    /// A window's occlusion changed (its delegate): when it draws again
    /// (deminiaturized, uncovered), the tabs that left it go back to their panes.
    /// - Parameter window: The window whose occlusion state changed.
    package func windowDidChangeOcclusion(_ window: NSWindow) {
        guard windowDraws(window) else { return }
        for (tabID, way) in returns where way.window === window {
            returns[tabID] = nil
            if let chrome = way.chrome, let home = way.home { home.takeBack(chrome) }
        }
    }

    /// The parked render window of `tabID`, for tests.
    package func panel(for tabID: String) -> AgentRenderPanel? { parked[tabID] }

    /// The frame of a render window of `size`: left of and below every
    /// screen, with a margin, so a screen added later at the old edge does
    /// not overlap it at once.
    package nonisolated static func frame(for size: NSSize, screens: [NSRect]) -> NSRect {
        let union = screens.reduce(NSRect.null) { $0.union($1) }
        let bounds = union.isNull ? NSRect.zero : union
        let margin: CGFloat = 10_000
        return NSRect(x: bounds.minX - size.width - margin, y: bounds.minY - size.height - margin,
                      width: size.width, height: size.height)
    }
}

/// One hidden tab's render window.
@MainActor
package final class AgentRenderPanel: NSPanel {
    /// The parked chrome left (a pane took it, or the tab closed).
    package var onRelease: (() -> Void)?
    private weak var webView: WKWebView?
    private var finished = false

    private let privateCalls: WebKitPrivateCalls

    /// Every render window's identifier: a pane whose content is in one takes it back when it shows.
    package static let windowIdentifier = NSUserInterfaceItemIdentifier.agentRenderWindow

    package init(viewport: NSSize, screens: [NSRect], privateCalls: WebKitPrivateCalls) {
        self.privateCalls = privateCalls
        super.init(contentRect: AgentRenderWindows.frame(for: viewport, screens: screens),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        identifier = Self.windowIdentifier
        hasShadow = false
        isOpaque = false
        backgroundColor = .clear
        alphaValue = 0
        ignoresMouseEvents = true
        sharingType = .none
        level = .normal
        hidesOnDeactivate = false
        collectionBehavior = [.transient, .ignoresCycle, .stationary, .canJoinAllSpaces]
        isExcludedFromWindowsMenu = true
        let content = AgentRenderContentView(frame: NSRect(origin: .zero, size: viewport))
        content.onSubviewLeave = { [weak self] in
            // AppKit is still removing the view: finish after it.
            Task { @MainActor [weak self] in self?.finish() }
        }
        contentView = content
    }

    /// The parked page's input window sits with this panel, off every screen: out of Mission Control (cmux#48535).
    /// The child is optional: macOS 14.0's AppKit sends nil (ShellWindow.addChildWindow), and AppKit ignores it.
    package override func addChildWindow(_ childWin: NSWindow?, ordered place: NSWindow.OrderingMode) {
        guard let childWin else { return }
        ChromiumPageWindowMissionControl.keepOut(childWin)
        super.addChildWindow(childWin, ordered: place)
    }

    /// Off every screen, always. A render window on a screen showed its page over the person's
    /// windows, the other apps' too: the panel draws nothing, but the Chromium page window it
    /// carries draws the page (cmux#56429: a chat's question card, "Answered in chat", over Slack).
    /// AppKit's constraint pulls a window that lies on no screen back onto one when it orders it,
    /// and a display change (an external display waking, a lid opening) moves it with a new frame:
    /// the constraint keeps the frame, and every frame set keeps its size and goes off the screens
    /// there are now.
    package override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    package override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        super.setFrame(AgentRenderWindows.frame(for: frameRect.size, screens: NSScreen.screens.map(\.frame)), display: flag)
    }

    package override func setFrameOrigin(_ point: NSPoint) { setFrame(NSRect(origin: point, size: frame.size), display: false) }

    // WebKit reads these from framework callbacks; the panel stays main-thread owned.
    package nonisolated override var canBecomeKey: Bool { false }
    package nonisolated override var canBecomeMain: Bool { false }
    /// Reports key without becoming key (WebKitTestRunner does the same):
    /// AppKit's real key window and keyboard focus are unaffected.
    package nonisolated override var isKeyWindow: Bool { true }

    package func park(_ chrome: NSView, webView: WKWebView?) {
        guard let content = contentView else { return }
        self.webView = webView
        if let webView { privateCalls.setOcclusionDetection(false, on: webView) }
        chrome.frame = content.bounds
        chrome.autoresizingMask = [.width, .height]
        orderBack(nil)
        content.addSubview(chrome)
        // Parked hidden in a pane until now: it shows here (a Chromium tab
        // presents on unhide).
        chrome.isHidden = false
        // focus-route: an agent render window, never a person's window; BrowserHost sits below the route
        if let webView { makeFirstResponder(webView) }
        content.layoutSubtreeIfNeeded()
    }

    /// Closes the window and turns occlusion detection back on; the chrome
    /// stays wherever it is now (a pane), or leaves the window.
    package func finish() {
        guard !finished else { return }
        finished = true
        if let webView { privateCalls.setOcclusionDetection(true, on: webView) }
        (contentView as? AgentRenderContentView)?.onSubviewLeave = nil
        contentView?.subviews.forEach { $0.removeFromSuperview() }
        contentView = nil
        orderOut(nil)
        close()
        let release = onRelease
        onRelease = nil
        release?()
    }
}

/// Reports when the parked chrome leaves (a pane added it to itself).
package final class AgentRenderContentView: NSView {
    package var onSubviewLeave: (() -> Void)?

    package override func willRemoveSubview(_ subview: NSView) {
        super.willRemoveSubview(subview)
        onSubviewLeave?()
    }
}
