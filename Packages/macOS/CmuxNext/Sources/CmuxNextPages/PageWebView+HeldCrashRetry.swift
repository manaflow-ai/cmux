import CmuxNextWakeups
import Foundation

/// A page whose crashes ran past ``PageCrashReloads/limit`` and that no host shows a crash notice for
/// (a viewer: Markdown, diff, the code and text editor, every page but the agent chat) is held with
/// nothing on screen but its frame. It was held for good: memory pressure that ended the viewers'
/// shared renderer four times in ten minutes left every viewer blank until the tab closed (Lawrence,
/// 2026-12-02, NIGHTLY 1.0.0-nightly.4680110030101; reproduced on cmux-lawrence-2: "page cmux.markdown
/// keeps crashing; not reloaded", then no DOM). Such a page now loads again after
/// ``PageCrashReloads/heldRetryDelay(attempt:)`` while the person can see it, and at once when it shows
/// again after that. Each try that crashes again doubles the wait, so a page that crashes as it loads
/// cannot spin; crashes that fall back inside the limit start the backoff over. A host that shows the
/// notice keeps the person's Reload, as before.
extension PageWebView {
    /// Whether a host shows a crash notice for this page (``onCrash``): only then is a held page the host's.
    var showsCrashNotice: Bool { onCrash != nil }

    /// Whether the held page may load again now: the person can see it.
    var shownForCrashRetry: Bool { isShownForCrashRetry?() ?? isShownForHealth }

    /// The page was held after its crashes ran out (``contentProcessTerminated()``): its timed retry starts.
    func scheduleHeldCrashRetry() {
        guard !showsCrashNotice, !isClosed else { return }
        heldCrashRetryWhenShown = false
        let timer = heldCrashTimer ?? DemandTimer(owner: "page.crash.heldRetry", clock: crashRetryClock)
        heldCrashTimer = timer
        // wakeup-allow: one bounded retry of a held page (30 s doubling to 10 min); cancelled when the page closes or loads again.
        timer.schedule(after: PageCrashReloads.heldRetryDelay(attempt: heldCrashRetries)) { @MainActor [weak self] in
            self?.heldCrashRetryDue()
        }
    }

    /// The backoff ended: the page loads again if it is seen, else when it shows.
    private func heldCrashRetryDue() {
        guard holdsCrash, !isClosed, !showsCrashNotice else { return }
        guard shownForCrashRetry else {
            heldCrashRetryWhenShown = true
            return
        }
        retryHeldCrash()
    }

    /// The page became visible (``viewDidMoveToWindow()``, ``viewDidUnhide()``): a held page whose backoff ended loads again.
    func retryHeldCrashIfShown() {
        guard heldCrashRetryWhenShown, holdsCrash, !isClosed, shownForCrashRetry else { return }
        retryHeldCrash()
    }

    /// Loads the held page again in a new process (``reloadAfterCrashes()``), keeping its crash count and
    /// its tries: a crash right after holds it again with the next, longer wait.
    private func retryHeldCrash() {
        let crashes = crashReloads, tries = heldCrashRetries + 1
        logger.error("page \(self.descriptor.id, privacy: .public) held after its crashes; loading again (try \(tries))")
        reloadCause = .crashRetry
        reloadAfterCrashes()
        crashReloads = crashes
        heldCrashRetries = tries
    }

    /// The page closed or its crashes fell back inside the limit: no timed retry, and the backoff starts over.
    func endHeldCrashRetry(resetBackoff: Bool) {
        heldCrashTimer?.cancel()
        heldCrashRetryWhenShown = false
        if resetBackoff { heldCrashRetries = 0 }
    }
}
