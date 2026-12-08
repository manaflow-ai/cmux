#if DEBUG || CMUX_BENCH_HOOKS
import CmuxNextCompat
import CmuxNextWakeups
import CoreGraphics
import Darwin
import Foundation
import ScreenCaptureKit

/// What a `debug.motion record_*` recording (``ScreenRecording``) shows: the kinds of ScreenCaptureKit filter, how one
/// is made from this process's content, how a running one is kept right while the app's windows change, and the
/// bounded ScreenCaptureKit call all of it goes through.
nonisolated extension ScreenRecording {
    /// What the stream shows (`record_start`'s `filter`).
    nonisolated enum Filter: String, Sendable {
        /// One window, transparent past it.
        case window
        /// The window's screen showing the app's windows listed when the filter was made.
        case display
        /// The window's screen showing this app: each of its windows from that window's own first frame, also one
        /// made after the start (a second window, a hover card, a menu).
        case app

        /// `asked` as `record_start` gives it (nil: `display`). A screen filter needs the window's screen; any other
        /// word is the window filter, as before `app` existed (a build without `app` answers `window` to it).
        init(asked: String?, hasDisplay: Bool) {
            self = hasDisplay ? Filter(rawValue: asked ?? "display") ?? .window : .window
        }

        /// The ScreenCaptureKit filter of this kind for `content` now, and the windows it names: the listed ones, for
        /// `app` the left-out ones. `displayID`: the screen of a screen filter; `target`: the recorded window, when it
        /// is still known.
        func make(_ content: SCShareableContent, display displayID: CGDirectDisplayID?, target: SCWindow?) throws
            -> (filter: SCContentFilter, windows: Set<CGWindowID>) {
            guard self != .window, let displayID else {
                guard let target else { throw Failure(description: "the recorded window is gone") }
                return (SCContentFilter(desktopIndependentWindow: target), [target.windowID])
            }
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw Failure(description: "ScreenCaptureKit lists no display \(displayID) for this process (\(content.displays.count) listed)")
            }
            // Never a window only the person may see (CaptureExcludedWindows: the join consent ask).
            let excluded = CaptureExcludedWindows().windowIDs
            if self == .app {
                let pid = getpid()
                let apps = content.applications.filter { $0.processID == pid }
                guard !apps.isEmpty else {
                    throw Failure(description: "ScreenCaptureKit lists no application for this process (\(content.applications.count) listed)")
                }
                let leftOut = content.windows.filter { excluded.contains($0.windowID) }
                return (SCContentFilter(display: display, including: apps, exceptingWindows: leftOut), Set(leftOut.map(\.windowID)))
            }
            // Every window of this app, on screen now or ordered out: a floating panel (the palette) is ordered out
            // until its shortcut, and an on-screen-only list never showed the palette (capture 636297df, 2026-11-29:
            // Cmd-P opened and closed it, the movie was idle throughout). The display filter shows each listed window
            // whenever it is on that display; a window made later is on no list until the filter is made again.
            let own = content.windows.filter { ($0.isOnScreen ? $0.frame.intersects(display.frame) : true) && !excluded.contains($0.windowID) }
            let listed = own.isEmpty ? [target].compactMap { $0 } : own
            guard !listed.isEmpty else { throw Failure(description: "ScreenCaptureKit lists no window of this process") }
            return (SCContentFilter(display: display, including: listed), Set(listed.map(\.windowID)))
        }

        /// From the window server, any thread: the windows a running filter of this kind depends on. `app`: this app's
        /// windows that ask not to be filmed (they are left out by id). Otherwise this app's on-screen windows.
        func watched() -> Set<CGWindowID> {
            if self == .app { return CaptureExcludedWindows().windowIDs }
            let pid = Int(getpid())
            let onScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
            return Set(onScreen.compactMap { info -> CGWindowID? in
                guard info[kCGWindowOwnerPID as String] as? Int == pid else { return nil }
                return (info[kCGWindowNumber as String] as? Int).map { CGWindowID($0) }
            })
        }
    }

    /// Keeps a running recording's filter right while the app's windows change (`Options.follows`). No timer and no
    /// observer: each callback of the stream (``frame(_:)``, on the recording's queue; one comes every refresh, also
    /// while nothing changes) may start one look, off that queue. A look reads the windows the filter depends on from
    /// the window server (``Filter/watched()``) and, only when they changed, lists this process's content again and
    /// replaces the stream's filter.
    ///
    /// `app` shows a new window by itself; its looks only leave out a window nobody may film that shows up mid-film,
    /// within ``CaptureExcludedWindows/recheck`` as every capture of cmux does. A `display` list shows a new window
    /// only after a look, so it looks at every callback, and the window is still late by the look and the replacement.
    nonisolated final class Follow: Sendable {
        nonisolated struct State: Sendable {
            var watched: Set<CGWindowID> = []
            var named: Set<CGWindowID> = []
            var lastLook: ContinuousClock.Instant?
            var looking = false
            var ended = false
            var updates = 0
            var error: String?
        }

        private let filter: Filter
        private let display: CGDirectDisplayID?
        private let interval: Duration
        // concurrency-allow: held only to copy or set these few values; no call out, wait or await runs under it.
        private let state = Mutex(State())

        init(_ filter: Filter, display: CGDirectDisplayID?) {
            self.filter = filter
            self.display = display
            interval = filter == .app ? CaptureExcludedWindows.recheck : .zero
        }

        /// The stream starts with a filter that names `named`, made when the window server showed `watched`.
        func started(watched: Set<CGWindowID>, named: Set<CGWindowID>) {
            state.withLock { $0.watched = watched; $0.named = named }
        }

        /// The recording ends: no look starts, and one that runs reports no error for a stream that stopped under it.
        func end() {
            state.withLock { $0.ended = true }
        }

        /// How often the filter was replaced, and why the last look failed ("" when it did not).
        var counts: (updates: Int, error: String) {
            state.withLock { ($0.updates, $0.error ?? "") }
        }

        /// On the recording's queue, at each callback of `stream`: starts a look when one is due and none runs.
        func frame(_ stream: SCStream) {
            let now = ContinuousClock.now
            let due = state.withLock { state -> Bool in
                guard !state.ended, !state.looking, state.lastLook.map({ now - $0 >= interval }) ?? true else { return false }
                state.looking = true
                state.lastLook = now
                return true
            }
            guard due else { return }
            let handed = Handed(stream)
            Task.detached(priority: .userInitiated) { [self] in
                await look(handed)
                state.withLock { $0.looking = false }
            }
        }

        @concurrent private func look(_ stream: Handed<SCStream>) async {
            guard #available(macOS 14.4, *) else { return }
            let watched = filter.watched()
            guard watched != state.withLock({ $0.watched }) else { return }
            do {
                let content = try await ScreenRecording.shareableContent()
                let (replacement, named) = try filter.make(content.value, display: display, target: nil)
                if named != state.withLock({ $0.named }) {
                    let _: Bool = try await ScreenRecording.deadline("replace the filter") { done in
                        stream.value.updateContentFilter(replacement) { error in done(error.map { .failure($0) } ?? .success(true)) }
                    }
                    state.withLock { $0.updates += 1 }
                }
                state.withLock { $0.watched = watched; $0.named = named; $0.error = nil }
            } catch {
                state.withLock { if !$0.ended { $0.error = "\(error)" } }
            }
        }
    }

    /// This process's shareable content: its windows, its application and the displays (macOS 14.4 and later; the
    /// list and a capture made from it need no Screen Recording grant).
    @available(macOS 14.4, *)
    static func shareableContent() async throws -> Handed<SCShareableContent> {
        try await deadline("list this process's windows") { done in
            SCShareableContent.getCurrentProcessShareableContent { content, error in
                done(content.map { .success(Handed($0)) } ?? .failure(error ?? Failure(description: "no shareable content")))
            }
        }
    }

    /// Runs `call` with a completion `done` and returns its result, or throws after ``callLimit``. The
    /// continuation resumes once: on the result or the deadline, whichever comes first; a late callback is dropped.
    static func deadline<T: Sendable>(_ what: String, limit: Duration = callLimit,
                                      _ call: (@escaping @Sendable (Result<T, any Error>) -> Void) -> Void) async throws -> T {
        let once = Once<T>()
        let timer = DemandTimer(owner: "debug.motion.record.deadline")
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
            once.set(continuation)
            call { once.resume($0) }
            timer.schedule(after: limit) {
                once.resume(.failure(Failure(description: "ScreenCaptureKit did not \(what) within \(limit)")))
            }
        }
    }

    /// A ScreenCaptureKit value handed from the queue or task that made it to the one that uses it, once.
    // crash-allow: ScreenCaptureKit makes the value and never touches it again; only the receiver reads it, after the hand-over.
    nonisolated struct Handed<T>: @unchecked Sendable {
        let value: T
        init(_ value: T) { self.value = value }
    }

    /// Resumes a continuation once; later results are dropped.
    private nonisolated final class Once<T: Sendable>: Sendable {
        // concurrency-allow: held only to take or set the continuation; resuming it happens after the unlock.
        private let slot = Mutex<CheckedContinuation<T, any Error>?>(nil)
        func set(_ continuation: CheckedContinuation<T, any Error>) { slot.withLock { $0 = continuation } }
        func resume(_ result: Result<T, any Error>) {
            let pending = slot.withLock { slot -> CheckedContinuation<T, any Error>? in
                defer { slot = nil }
                return slot
            }
            pending?.resume(with: result)
        }
    }
}
#endif
