import AppKit
import CmuxNextCompat
import CmuxNextDesign

/// The pushes to one page's document that only someone who sees the page needs (plans/cmux-next/PATTERNS.md P10,
/// Chrome's rule: a page nobody sees costs nothing). Each settings write woke every page, hidden ones too, and each
/// built its theme or scale script and ran it in its document. Now, while the page is hidden (it is in no window,
/// or it or an ancestor is hidden), the newest push of each name waits here and the router holds its whole-state
/// events (``PageRouter/holdsPushes``); when the page shows, each owed push goes once, in the order first owed,
/// then the router's held events, all before the view tells the engine and its owner that the page shows
/// (``noteVisibility()``), so the page's first frame has them.
///
/// The rule of the agent pane's `AgentPaneShownPushes` (newest by name, first owed first, sent when seen), at the
/// page host's level, which that module builds on and so cannot share. Its hidden test is narrower: a page in a
/// window nobody sees (an occluded window, an offscreen parking) keeps its pushes, as a parked spare and a page
/// drawn away keep drawing so that they show their last frame at once, and no window watch is added per page.
///
/// Held here: the interface scale (`app.uiScale`, the type and density scales, Agent Chat Zoom for a page that
/// follows it), the static status look in the theme (the setting, the sidebar cards, Reduce Motion, motion), and
/// a color change of the theme while the page is in no window (``pushTheme()``). Everything else the page gets goes
/// at once; a color change in a window too (``PageWebView`` `themeFollower`, cx-8w027.12), which a hidden page
/// takes so that its first frame after a theme change has the new colors.
@MainActor
final class PageShownPushes {
    private weak var page: PageWebView?
    /// The pushes owed, by name, in the order first owed; each reads its value when it runs.
    private var owed: [(name: String, send: @MainActor (PageWebView) -> Void)] = []
    /// The page's visibility at its last change: hidden until it is in a window.
    private(set) var hidden = true
    /// Pushes that waited because the page was hidden (tests).
    private(set) var heldCount = 0
    /// Cancelled when replaced or when this is released (``OwnedTask``).
    private var uiScale: OwnedTask?
    private var statusLook: OwnedTask?
    /// Reduce Motion and the motion switches: not observable through Observation.
    private var motion: [MainActorObservation] = []

    init(_ page: PageWebView) {
        self.page = page
    }

    /// Names of the pushes owed (tests).
    var owedNames: [String] { owed.map(\.name) }

    /// Starts following the settings the page's look reads; their first values are owed until the page shows.
    func follow() {
        page?.router.holdsPushes = hidden
        page?.router.sightCheck = { [weak self] in self?.noteVisibility() }
        followUIScale()
        // task-owner: this page's status look; cancelled when this is released
        statusLook = Task { [weak self] in
            for await _ in ObservationStream({ (DesignSettings.shared.statusIndicator.animation, SidebarRowTokens.current.card) }) {
                guard let self else { return }
                self.pushStatusLook()
            }
        }.owned()
        motion = [
            MainActorObservation(NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, center: NSWorkspace.shared.notificationCenter) { [weak self] in
                self?.pushStatusLook()
            },
            MainActorObservation(Motion.reduceMotionDidChange) { [weak self] in
                self?.pushStatusLook()
            },
            // The master motion switch, a category switch or the speed: `data-cmux-motion` follows.
            MainActorObservation(Motion.speedDidChange) { [weak self] in
                self?.pushStatusLook()
            },
        ]
    }

    /// Follows the interface scale, and Agent Chat Zoom while the page follows it (``PageWebView/followsChatZoom``).
    /// A change while hidden still tells the page's host at once (``PageWebView/onZoomChange``): a host sizes
    /// itself from ``PageWebView/pageZoom``, which reads the settings, not the page.
    func followUIScale() {
        uiScale?.cancel()
        let chatZoom = page?.followsChatZoom ?? false
        // task-owner: this page's interface scale; cancelled by the next follow and when this is released
        uiScale = Task { [weak self] in
            for await _ in ObservationStream({ (DesignSettings.shared.uiScale, Typography.pageScale, Typography.pageDensityScale, Typography.pageDensityTextScale, Typography.pageRowTextScale, chatZoom ? DesignSettings.shared.agentPaneZoom : 1, DesignSettings.shared.pageMetrics) }) {
                guard let self else { return }
                self.push("uiScale") { $0.applyUIScale() }
                if self.hidden { self.page?.onZoomChange?() }
            }
        }.owned()
    }

    /// The theme carries the static status look (`data-status-indicators`, cx-sya4n) and the sidebar cards' sizes
    /// (`--cmux-sidebar-card-*`): a change of either, of Reduce Motion or of the motion switches pushes it again.
    private func pushStatusLook() {
        push("theme") { $0.applyTheme() }
    }

    /// A color change of the page's scope: at once while the page is in a window, hidden or not (cx-8w027.12), or
    /// while it shows. A hidden page in no window owes it: the move that places the page next builds its theme in
    /// the scope it resolves there, window or not (``PageWebView/applyThemeAfterMove(caller:)``: a page in a scoped
    /// superview with no window resolves that scope), and the owed push goes when the page shows.
    func pushTheme() {
        guard let page else { return }
        guard page.window == nil, hidden else { return page.applyTheme() }
        push("theme") { $0.applyTheme() }
    }

    /// Runs `send` now while the page shows; else owes it in place of an older push of the same name. A page that
    /// came into sight with no callback of its own (an ancestor moved from a hidden container into a shown one in the
    /// same window) is found shown here (``noteVisibility()``, one walk up its ancestors), and what it owes goes now.
    func push(_ name: String, _ send: @escaping @MainActor (PageWebView) -> Void) {
        guard let page else { return }
        guard hidden else { return send(page) }
        if let index = owed.firstIndex(where: { $0.name == name }) {
            owed[index].send = send
        } else {
            owed.append((name, send))
        }
        noteVisibility()
        if hidden { heldCount += 1 }
    }

    /// Reads the page's visibility again: its view moved, or it or an ancestor hid or showed. When the page
    /// shows now, what is owed goes, then the router's held events; the caller tells the engine and the owner that
    /// the page shows only after this returns.
    func noteVisibility() {
        guard let page else { return }
        let hidden = page.window == nil || page.isHiddenOrHasHiddenAncestor
        guard hidden != self.hidden else { return }
        self.hidden = hidden
        if !hidden {
            let sends = owed
            owed.removeAll()
            for push in sends { push.send(page) }
        }
        page.router.holdsPushes = hidden
    }
}
