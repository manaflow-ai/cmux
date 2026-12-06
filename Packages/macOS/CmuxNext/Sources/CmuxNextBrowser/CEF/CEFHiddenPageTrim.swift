import CmuxNextCompat
import Foundation
import os

/// Makes a kept hidden chat page cheaper without letting it go (CMUX-571, goal memory-per-chat). Leo, 2026-11-17:
/// "we cannot trade off instant loads. instant > memory", so a hidden chat keeps its page and its switch back draws
/// it at once; what goes is what Chromium can rebuild: its caches, and the frames and tiles of pages no one sees.
///
/// ``delay`` (10 s) after the newest hide of a cmux page, while a cmux page is still hidden, Chromium gets one
/// memory-pressure notice (`Memory.simulatePressureNotification`, ``level``) through one hidden page's DevTools
/// session, at most once per ``minimumGap``. A hide inside the wait moves it to 10 s after that hide, so a burst of
/// switches costs one round. Nothing is reloaded: every page keeps its DOM, scroll and state.
/// A hidden page's window buffers go at its hide (`CEFSwitches.hiddenWindowCompositor`).
///
/// Chromium answers the notice in the browser process (content/browser/devtools/protocol/memory_handler.cc returns
/// Success, so no renderer gets the message; Blink has no handler, and RenderProcessHostImpl passes browser pressure
/// on to renderers only on Android and CastOS, and then to all of them): `MemoryPressureSource` runs every listener
/// of the whole browser process, synchronously, inside the shim's `SendDevToolsMessage`, on the main thread, and
/// each notice runs them all again. One notice per
/// hidden page made a round of N pages N process-wide purges in a row: 12 of the 17 NIGHTLY hangs in
/// `cmux_shim_devtools_call` of 2026-11-17/18 (2.1-4.6 s each, 2-5% CPU, page-ins) came from builds with that loop
/// (HQ #8689, #13672). So a round sends one notice, whatever the number of hidden pages.
///
/// One notice still held the main thread 2.8 and 8.1 s on cosmic-gray (2026-11-29, build 45a777e, hang signature
/// dc1c456234), both under the kernel's own pressure warning with 16-17 GB of swap: a process-wide purge on a
/// swapping host touches pages that are swapped out. So no round goes out while the host is under pressure (the
/// kernel's notice already reached Chromium's own `MemoryPressureMonitor`, so the simulated one only repeats it, at
/// its most expensive), and a round that held the main thread past ``slowRound`` doubles the gap before the next
/// one, up to ``longestGap``.
@MainActor
final class CEFHiddenPageTrim {
    /// Chromium's pressure level the notice names. `"moderate"` avoids wiping cached browser tab tiles/frames across the process.
    nonisolated static let level = "moderate"
    /// From the newest hide to the notice.
    nonisolated static let delay: Duration = .seconds(10)
    /// The least time between two rounds.
    nonisolated static let minimumGap: Duration = .seconds(60)
    /// A round that held the main thread longer doubles the gap after it.
    nonisolated static let slowRound: Duration = .milliseconds(250)
    /// The widest gap the doubling reaches.
    nonisolated static let longestGap: Duration = .seconds(30 * 60)

    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "cef.hidden-page-trim")
    /// The cmux pages hidden now (the runtime's open tabs).
    private let hiddenPages: @MainActor () -> [CEFTab]
    private let notify: @MainActor (CEFTab) async -> Bool
    private let now: () -> ContinuousClock.Instant
    /// The kernel's memory pressure level now (one sysctl); nil when unknown.
    private let hostPressure: @MainActor () -> MemoryPressureLevel?
    private var lastNotice: ContinuousClock.Instant?
    /// The gap before the next round: ``minimumGap``, doubled by each slow round.
    private(set) var gap: Duration = CEFHiddenPageTrim.minimumGap
    /// Rounds sent (tests).
    private(set) var notices = 0
    /// Rounds skipped because the host was under memory pressure (tests).
    private(set) var skippedUnderPressure = 0

    init(now: @escaping () -> ContinuousClock.Instant = { .now },
         hostPressure: @escaping @MainActor () -> MemoryPressureLevel? = { KernelMemoryPressureLevel().read() },
         hiddenPages: @escaping @MainActor () -> [CEFTab],
         notify: @escaping @MainActor (CEFTab) async -> Bool) {
        self.now = now
        self.hostPressure = hostPressure
        self.hiddenPages = hiddenPages
        self.notify = notify
    }

    /// A cmux page hid: no-op. Routine internal-page hides must not trigger browser-wide simulated memory-pressure purges
    /// that wipe warm browser tab tiles/frames (real host pressure reaches Chromium directly via the kernel monitor, and
    /// per-renderer JS heap GC still runs via `CEFPageRendererGC`). `trim()` remains available for explicit callers/tests.
    func pageHidden() {}

    /// The notice itself, through `tab`'s DevTools. False when it did not reach Chromium or got no answer (the page
    /// closed meanwhile).
    static func notice(_ tab: CEFTab) async -> Bool {
        (try? await tab.devTools(method: "Memory.simulatePressureNotification", params: ["level": level], timeout: .seconds(10))) != nil
    }

    /// Sends the notice once, through the first cmux page hidden now, or the next when it could not take it (a page
    /// closing); none when none is hidden or the host is under memory pressure.
    func trim() async {
        let pages = hiddenPages()
        guard !pages.isEmpty else { return }
        if let level = hostPressure(), level != .normal {
            // The kernel already told Chromium; a simulated purge now pages swapped memory in on the main thread.
            lastNotice = now()
            skippedUnderPressure += 1
            logger.notice("hidden page trim: skipped, host memory pressure \(level.rawValue, privacy: .public)")
            return
        }
        let start = now()
        lastNotice = start
        notices += 1
        // Notice, not info: the field log keeps it (the bench reads it to see the round ran).
        logger.notice("hidden page trim: pressure notice (one) for \(pages.count, privacy: .public) hidden cmux pages")
        for page in pages {
            if await notify(page) { break }
        }
        gap = Self.gap(after: now() - start, previous: gap)
    }

    /// The gap after a round that took `took`: doubled (up to ``longestGap``) when it passed ``slowRound``, else
    /// `previous`.
    nonisolated static func gap(after took: Duration, previous: Duration) -> Duration {
        took > slowRound ? min(longestGap, previous * 2) : previous
    }

    /// ``delay``, or longer when the last round was less than `gap` before `now`.
    nonisolated static func nextDelay(since last: ContinuousClock.Instant?, now: ContinuousClock.Instant,
                                      gap: Duration = minimumGap) -> Duration {
        guard let last else { return delay }
        return max(delay, gap - (now - last))
    }
}
