import AppKit
import CmuxNextDesign
import os

/// The see-through switch (fork API 17, `cmux_shim_tab_set_transparent_background`) sent again on every event that can
/// reset it, whatever cmux last sent.
///
/// Leo's NIGHTLY painted the left chat pane fully opaque at the Mocha base, rgb(30,30,45), for a while before it turned
/// see-through again (Mocha, opacity 0.9, glass-clear, a wallpaper; not reproduced on a DEV build). The page background
/// under a see-through page is the theme color (`PageBackground.themeARGB`), and only the switch hides it. cmux sent the
/// switch once per browser (`applyPageBackground` skips a page its memo calls see-through), so anything in Chromium that
/// drops it -- a new render process after a crash, a navigation or a cross-origin swap, a page window shown again after a
/// hide -- left the theme color showing until something unrelated sent it again. Each of those events now sends it
/// again (``reassertSeeThrough(_:)``), and the color under the switch of a see-through cmux page carries the window's
/// opacity (``PageBackground/seeThroughFallbackARGB(_:opacity:)``), so a dropped switch shows at most that.
///
/// Every resend of a see-through cmux page, and every one that finds cmux's own memo off, leaves a line in the unified
/// log, release builds included (`Logger.notice`):
///
///     log show --last 1d --style compact --predicate 'subsystem == "com.cmuxterm.app.next" AND category == "page-see-through"'
///
/// The fork has no read of the switch, so "found off" is cmux's memo; a line with `memo=on` before the pane turned
/// see-through again names Chromium as the one that dropped it.
enum SeeThroughReassert: String, Sendable, CaseIterable {
    /// The main frame began a load (`OnLoadingStateChange(loading)`; a reload after a renderer crash starts here).
    case loadStart = "load-start"
    /// The main frame committed a document (`OnLoadStart`): a navigation, a cross-origin swap, a restored page.
    case commit
    /// The render process ended (`OnRenderProcessTerminated`); the page comes back in a new one.
    case rendererGone = "renderer-gone"
    /// The page became visible after a hide (`CEFTab.setContentVisible(true)`).
    case shown
    /// Element fullscreen ended (`OnFullscreenModeChange(browser, false)`): Chromium's fullscreen
    /// backdrop can leave a see-through page painted solid black until an unrelated repaint.
    case fullscreenExit = "fullscreen-exit"
}

private let seeThroughLog = Logger(subsystem: "com.cmuxterm.app.next", category: "page-see-through")

extension CEFTab {
    /// Sends the see-through switch again for a page that shows the pane's ground (``showsPaneGround``), whatever the
    /// memo says: Chromium may have dropped it (see `SeeThroughReassert`). A memo that is off for this browser takes
    /// the whole background again (``applyPageBackground(to:)``), color and switch.
    func reassertSeeThrough(_ trigger: SeeThroughReassert) {
        guard !isClosed, showsPaneGround, runtime.forkAPIVersion >= Self.seeThroughForkAPI,
              let browser = browserID, let shim = runtime.shim else { return }
        let memoOn = sentBackgroundBrowser == browser && seeThroughSent
        if memoOn { _ = shim.tabSetTransparentBackground(browser, 1) } else { applyPageBackground() }
        if trigger == .fullscreenExit { applyHostBackdrop(); host.hostView.needsDisplay = true }
        let line = Self.seeThroughReassertLine(trigger: trigger, browser: browser, tab: "\(id.rawValue)", memoOn: memoOn,
                                               cmuxPage: pageSeeThrough)
        if Self.seeThroughReassertIsNotable(memoOn: memoOn, cmuxPage: pageSeeThrough) {
            seeThroughLog.notice("\(line, privacy: .public)")
        } else {
            seeThroughLog.debug("\(line, privacy: .public)")
        }
    }

    /// A resend worth a line in a release build's log: every one of a see-through cmux page (rare: loads, crashes,
    /// shows) and every one that found cmux's own memo off. A web page's resend at each navigation stays at debug.
    nonisolated static func seeThroughReassertIsNotable(memoOn: Bool, cmuxPage: Bool) -> Bool { cmuxPage || !memoOn }

    /// The log line of one resend (``reassertSeeThrough(_:)``).
    nonisolated static func seeThroughReassertLine(trigger: SeeThroughReassert, browser: Int32, tab: String, memoOn: Bool,
                                                   cmuxPage: Bool) -> String {
        "see-through reapplied trigger=\(trigger.rawValue) browser=\(browser) tab=\(tab) memo=\(memoOn ? "on" : "off")"
            + " cmux-page=\(cmuxPage)"
    }

    /// The color sent under the see-through switch (``applyPageBackground(to:)``): a see-through cmux page's carries
    /// the window's opacity, so a dropped switch shows the theme color at most as opaque as the window is set to.
    func pageBackgroundARGB(base: UInt32) -> UInt32 {
        guard pageSeeThrough else { return base }
        return PageBackground.seeThroughFallbackARGB(base, opacity: container.themeScope.shownWindowOpacity)
    }
}

extension PageBackground {
    /// `argb` with its alpha at `opacity` (0...1, clamped; a non-finite one keeps `argb`): never more opaque than
    /// `argb` itself.
    static func seeThroughFallbackARGB(_ argb: UInt32, opacity: Double) -> UInt32 {
        guard opacity.isFinite else { return argb }
        let alpha = UInt32((min(max(opacity, 0), 1) * 255).rounded())
        return (min(alpha, argb >> 24) << 24) | (argb & 0x00FF_FFFF)
    }
}
