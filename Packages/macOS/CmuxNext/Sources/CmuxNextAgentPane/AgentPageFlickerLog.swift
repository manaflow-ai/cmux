public import AppKit
import CmuxNextCompat
import Foundation
import os

nonisolated private let flickerLogger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-pane.flicker-log")

/// An always-on record, with no UI, of what can make an agent page flash, so a flash Leo mentions can
/// be matched to its time (Leo, 2026-11-04: "it's because of an entire re-render of the thing ... a
/// flicker across nearly the full screen"). One JSON object per line, each with `at` in UTC:
///
/// - `web-content-ended`: the page's WebContent process ended (``AgentPageTerminations``).
/// - `navigation`: the pane's main frame committed a document (a load or a reload).
/// - `reload`: a reload of the pane's page started, with its `cause` (``PageReloadCause``: `app.health`,
///   `web-update`, `user`, `crash-retry`; `unknown` for one the page asked for itself) and whether it was `covered`.
/// - `window-occlusion`: a window became visible or occluded.
/// - From the page (`diag.flicker`, webviews `acpmux/flickerLog.ts`): `page-load` (its navigation
///   type), `visibility` (the document's visibility), `transcript-mount` (the transcript's root
///   mounted; `n` over 1 is a remount), `transcript-replace` (the chat drew a frame with none of its
///   rows from before), `remount` (a row drew again from nothing), `reply-unpainted` (a turn ended
///   with a reply the followed view did not paint), `long-frame` (a frame over 100 ms while visible) and `frames`
///   (at most once a second while the page changes: its frame intervals' `p50`, `p95` and `max`, and
///   `miss120` and `miss60`, the frames a 120 Hz or a 60 Hz display would miss; `cmux perf record` reads them),
///   `focus-lost`, `host-line` (a host line such as a failure with its Retry came on screen or
///   went, and how long it showed), `first-load` (how a shown chat page loaded: whether a drawn copy showed first, when
///   content and the final state first painted, and the frames that moved the composer or bottom row), and
///   `fold-copy-orphan` (the transcript took out fold copies no playing fold owned: `n`, and `fold`).
///
/// The file is a two-file ring under the app's state root:
/// `<Application Support>/<bundle id>/diagnostics/agent-page-flicker.ndjson`, which becomes
/// `agent-page-flicker.1.ndjson` when a write would take it past ``maximumBytes``. Nothing in a line is the
/// person's text: a page name (`chat:<session>` or `new-tab`), a pid, numbers and short words.
/// Writes run on a utility queue, never the main thread: a caller's turn only builds the line.
///
/// The composition root makes the app's one (``forAppRun()``) and hands it to every pane through
/// ``AgentPaneShared/flickerLog``; a pane without one (tests, tools) writes nothing.
@MainActor public final class AgentPageFlickerLog {
    nonisolated static let fileName = "agent-page-flicker.ndjson"
    nonisolated static let olderName = "agent-page-flicker.1.ndjson"
    /// One half of the ring. A busy chat writes a `long-frame` line every few hundred ms: in Leo's
    /// NIGHTLY (2026-11-15) about 30 KB a minute, so the old 256 KB half rolled in 9 minutes and the
    /// lines from when his chat stopped showing replies (22:17Z) were gone when looked for. 8 MB a
    /// half keeps at least 4.5 hours at that rate (``minimumCoverage``) and at most 16 MB on disk.
    nonisolated static let maximumBytes = 8 * 1024 * 1024
    /// What the newest full half must cover at the busiest rate seen (``busiestBytesPerMinute``).
    nonisolated static let minimumCoverage: TimeInterval = 3 * 60 * 60
    nonisolated static let busiestBytesPerMinute = 30 * 1024
    /// The page's method; answered in ``AgentPaneBridge`` before ``AgentPaneRequest``, never logged.
    nonisolated static let method = "diag.flicker"
    /// The kinds a page may write (every `record` kind in webviews `acpmux/flickerLog.ts`, which a
    /// test reads), and the most events one call carries. `transcript-replace`, `remount` and
    /// `reply-unpainted` were missing, so the page's own detector of an unpainted reply was dropped
    /// here and never reached the file (Leo, 2026-11-15: "now there's just no response from you?").
    nonisolated static let pageKinds: Set<String> = [
        "page-load", "visibility", "transcript-mount", "transcript-replace", "remount", "reply-unpainted",
        "long-frame", "frames", "focus-lost", "first-load", "host-line", "fold-copy-orphan",
        // A web swap's probe (graceful-swap.py reads it) and an undeclared layout move (motionAudit.ts).
        "swap", "layout-undeclared",
    ]
    nonisolated static let maximumPageEvents = 32

    /// The app run's ring, for the composition root to make once; nil outside an app bundle
    /// (package tests, tools), so they never write it.
    public nonisolated static func forAppRun() -> AgentPageFlickerLog? {
        guard Bundle.main.bundleURL.pathExtension == "app", let bundle = Bundle.main.bundleIdentifier, !bundle.isEmpty,
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return AgentPageFlickerLog(directory: support.appending(path: bundle).appending(path: "diagnostics", directoryHint: .isDirectory))
    }

    nonisolated let directory: URL
    /// This ring's half (``maximumBytes``; tests pass a small one).
    nonisolated let bound: Int
    private nonisolated let queue = DispatchQueue(label: "com.cmuxterm.app.next.agent-page.flicker-log", qos: .utility)
    private nonisolated let writer: CoalescingFileWriter
    /// Whether a pane asked for window occlusion lines (``watchWindows()``).
    private(set) var watchingWindows = false

    nonisolated init(directory: URL, bound: Int = AgentPageFlickerLog.maximumBytes) {
        self.directory = directory
        self.bound = bound
        writer = CoalescingFileWriter(queue: queue, window: 1, onError: { _, error in
            flickerLogger.error("agent page flicker log write failed: \(String(describing: error), privacy: .public)")
        })
    }

    nonisolated var url: URL { directory.appending(path: Self.fileName) }

    /// Appends one line: `fields` with `at` (UTC, milliseconds) first.
    nonisolated func record(_ kind: String, at date: Date = Date(), _ fields: [String: Any] = [:]) {
        guard let line = Self.line(kind: kind, at: date, fields: fields) else { return }
        append([line])
    }

    /// The page's events (`{events: [{kind, at, ...}]}`) for the pane showing `page`: only known
    /// kinds and short scalar fields, at most ``maximumPageEvents``.
    nonisolated func recordPage(_ params: [String: Any]?, page: String, pid: Int32) {
        let lines = Self.pageLines(params, page: page, pid: pid)
        if !lines.isEmpty { append(lines) }
    }

    /// A page's `diag.flicker` batch, the one route for both page hosts: its events to the focus log
    /// and the ring file, and a `long-frame` among them to app health (`busy`), whether or not the
    /// ring file is on. Only the old host reported `busy`: on the page host (every Chromium chat) a
    /// visible chat drawing 77 long frames in its last minute read as "Not answering for 60 s" and
    /// was reloaded under Leo (2026-12-01 13:10:57Z; Leo, 2026-11-29: "every now and then the entire
    /// chat re-renders ... we can't be having these weird intermittent refreshes").
    static func route(
        _ params: [String: Any]?,
        focusLost: ([String: Any]?) -> Void,
        record: ([String: Any]?) -> Void,
        busy: () -> Void
    ) {
        focusLost(params)
        record(params)
        if hasLongFrame(params) { busy() }
    }

    /// Whether the page's events (`{events: [...]}`) hold a `long-frame`.
    nonisolated static func hasLongFrame(_ params: [String: Any]?) -> Bool {
        (params?["events"] as? [Any])?.contains { ($0 as? [String: Any])?["kind"] as? String == "long-frame" } ?? false
    }

    /// A pane's page name in a line: `chat:<session>`, or `new-tab`.
    static func pageName(_ view: AgentPaneView) -> String {
        view.model.sessionId.map { "chat:\($0)" } ?? "new-tab"
    }

    /// Waits for every queued write (tests).
    nonisolated func flush() { writer.flush() }

    nonisolated static func pageLines(_ params: [String: Any]?, page: String, pid: Int32) -> [Data] {
        guard let events = params?["events"] as? [Any] else { return [] }
        return events.prefix(maximumPageEvents).compactMap { item -> Data? in
            guard let event = item as? [String: Any], let kind = event["kind"] as? String, pageKinds.contains(kind) else { return nil }
            let at = (event["at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) } ?? Date()
            var fields: [String: Any] = ["page": page, "from": "page"]
            if pid != 0 { fields["pid"] = Int(pid) }
            for (key, value) in event where !["kind", "at", "page", "pid", "from"].contains(key) {
                guard key.count <= 16 else { continue }
                if let text = value as? String, text.count <= 32 {
                    fields[key] = text
                } else if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                    fields[key] = (number.doubleValue * 10).rounded() / 10
                } else if let flag = value as? Bool {
                    fields[key] = flag
                }
            }
            return line(kind: kind, at: at, fields: fields)
        }
    }

    nonisolated static func line(kind: String, at date: Date, fields: [String: Any]) -> Data? {
        var object = fields
        object["kind"] = kind
        object["at"] = Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
        guard JSONSerialization.isValidJSONObject(object),
              var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
        data.append(0x0A)
        return data
    }

    private nonisolated func append(_ lines: [Data]) {
        // One coalesced append per window, bounded in memory (CoalescingFileWriter), so a chatty
        // page costs a few writes a second instead of one open/seek/write/close per event.
        writer.append(lines.reduce(Data(), +), to: url, rotatingTo: directory.appending(path: Self.olderName), limit: UInt64(bound))
    }

    /// Records every window's occlusion flip from now on (each agent pane calls it; the first turns it on).
    /// The app's one window occlusion observer (`SurfaceInvariantMonitor`) hands each flip to
    /// ``recordOcclusion(of:)``; the log keeps no observer of its own.
    func watchWindows() {
        watchingWindows = true
    }

    /// One `window-occlusion` line for `window`'s flip, once a pane asked for them.
    public func recordOcclusion(of window: NSWindow) {
        guard watchingWindows else { return }
        record("window-occlusion", [
            "window": window.windowNumber,
            "visible": window.occlusionState.contains(.visible),
            "type": String(describing: type(of: window)),
        ])
    }
}
