import AppKit
import CmuxNextPages
import CmuxNextWakeups
import Foundation
import os

/// Quit: stopping Chromium (``shutdown(timeout:stopsEngine:beforeEngineStop:)``) and refusing new browsers meanwhile.
extension CEFRuntime {
    /// False once quit began to stop Chromium: CEF aborts making a browser after its shutdown
    /// began. AppKit still closes the windows after CefShutdown, and a hidden tab's view unhid
    /// there created one (crash on quit, NIGHTLY 1.0.0-nightly.3953614980201).
    var acceptsNewBrowsers: Bool { Self.acceptsNewBrowsers(state: state, stopping: shutdownSequence != nil) }

    static func acceptsNewBrowsers(state: State, stopping: Bool) -> Bool {
        state != .shutDown && !stopping
    }

    /// How long quit waits for Chromium to commit every cookie store before CefShutdown
    /// (`flushCookieStores`). A flush takes milliseconds on an idle disk.
    static let cookieFlushLimit: Duration = .milliseconds(500)

    /// Closes every browser, waits (without blocking the main thread) until
    /// the Chromium windows are destroyed or `timeout` passes, commits every
    /// cookie store (main thread free, at most `cookieFlushLimit`), then awaits
    /// `beforeEngineStop` (the App hides its windows, drains its state files and bounds
    /// the block that follows) and calls CefShutdown, logging how long it held the main thread.
    /// The App awaits this from `applicationShouldTerminate` (terminate-later),
    /// so the run loop keeps pumping CEF meanwhile.
    ///
    /// CefShutdown blocks the main thread for 2 to 3.4 s at quit (cmuxterm-hq#6338: its
    /// thread pool's shutdown tasks and child processes, under load), and in most of those
    /// quits the quit deadline ended the process inside it, before Chromium's own cookie
    /// flush finished. The flush here runs first, while the main thread is free.
    func shutdown(timeout: Duration) async {
        await shutdown(timeout: timeout, beforeEngineStop: {})
    }

    /// `stopsEngine` false (an update's relaunch, ask-ad4a68e740): the pages close and the cookies reach disk as on any
    /// quit, then the process ends without CefShutdown (the path a timed-out close already takes), not 1 to 3.4 s later.
    func shutdown(timeout: Duration, stopsEngine: Bool = true, beforeEngineStop: @MainActor () async -> Void) async {
        if state == .loading {
            // The library is still mapping: never initialize after quit began.
            state = .shutDown
            return
        }
        // A second quit while the first waits would replace its waiter.
        guard state == .ready, shutdownSequence == nil, let shim else { return }
        // A pane's browser still being made (`pendingWindows`) counts as live: Chromium makes it after
        // `closeAll`, and `browserCreated` closes it.
        var sequence = CEFShutdownSequence(liveBrowsers: tabsByBrowser.count + pendingWindows.count, windows: Int(shim.windowCount()))
        sequence.begin()
        shutdownSequence = sequence
        // The stopping engine answers no DevTools call (a page picture among them): each waiter ends now with
        // `closed`, not after the browsers close or the timeout, and a late answer is dropped.
        devToolsCalls.failAll(where: { _ in true }, with: BrowserTabError.closed)
        unawaitedDevTools.removeAll()
        shim.closeAll()
        pump?.pumpNow()
        shutdownProgressed()
        if shutdownSequence?.phase != .readyToShutdown, timeout > .zero {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                shutdownWaiter = continuation
                shutdownTimeout = Task { @MainActor [weak self] in
                    // wakeup-allow: one-shot shutdown deadline, cancelled when Chromium reports closed
                    do { try await Task.sleep(for: timeout) } catch { return }
                    self?.resumeShutdownWaiter()
                }
            }
        }
        shutdownTimeout?.cancel()
        shutdownTimeout = nil
        devToolsCalls.failAll(where: { _ in true }, with: BrowserTabError.closed)
        // Also when the close timed out and CefShutdown is skipped: the cookies still reach disk.
        await flushCookieStores(shim, limit: Self.cookieFlushLimit)
        siteReplies.failAll(where: { _ in true }, with: BrowserTabError.closed)
        pump?.stop()
        guard shutdownSequence?.phase == .readyToShutdown else {
            logger.error("CEF shutdown timed out; exiting without CefShutdown")
            state = .shutDown
            return
        }
        await beforeEngineStop()
        guard stopsEngine else {
            logger.notice("CEF pages closed; exiting without CefShutdown for an update's relaunch")
            state = .shutDown
            return
        }
        let stopping = ContinuousClock.now
        shim.shutdown()
        state = .shutDown
        logger.notice("CEF shutdown complete: CefShutdown held the main thread \(ContinuousClock.now - stopping, privacy: .public)")
    }

    /// Commits every profile's cookie store (`cmux_shim_flush_cookie_stores`) and waits, with the
    /// main thread free and CEF pumped, for Chromium's answer or `limit`.
    private func flushCookieStores(_ shim: CEFShimLibrary, limit: Duration) async {
        let started = ContinuousClock.now
        do {
            let reply = try await engineReply(label: "cookie flush", timeout: limit) { shim.flushCookieStores($0) }
            logger.notice("CEF cookie stores flushed: \(reply.value, privacy: .public) in \(ContinuousClock.now - started, privacy: .public)")
        } catch {
            logger.error("CEF cookie flush before shutdown: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Called after every close/destroy event during shutdown. A pane's browser still being made
    /// (`pendingWindows`) holds it too, while its Chromium window may not exist yet: its browser is
    /// closed when Chromium makes it (`browserCreated`), and `shutdown`'s timeout bounds the wait.
    /// Without it, no open window let quit call CefShutdown under the creation.
    func shutdownProgressed() {
        guard shutdownSequence != nil else { return }
        if let shim, shim.windowCount() == 0, tabsByBrowser.isEmpty, pendingWindows.isEmpty {
            shutdownSequence?.windowDestroyed(remaining: 0)
        }
        if shutdownSequence?.phase == .readyToShutdown { resumeShutdownWaiter() }
    }

    private func resumeShutdownWaiter() {
        let waiter = shutdownWaiter
        shutdownWaiter = nil
        waiter?.resume()
    }
}
