import Foundation
import os

/// Pages' screen shares in the Screen Sharing helper (plans/cmux-next/browser-permissions-shared-helper.md §7.1).
/// Chromium runs in cmux's process, so a capture it made itself was charged to cmux: macOS asked for cmux's
/// Screen Recording grant and made cmux quit and reopen to apply it. With a helper (``BrowserCaptureHelper``)
/// and an engine with the external capture API (`CEFShimCapture`), a page's getDisplayMedia() goes here
/// instead: one capture worker in the helper (`cmux-screen-sharing __browser-capture`) lists what can be
/// shared, the person picks it in the prompt bar, and the shim hands Chromium the worker's frames under a
/// single-use consent for that pick (`CEFShim/src/shim_capture.mm`).
///
/// The helper's grant: a page's share waits while it is off, with the bar saying where to turn it on, and the
/// request completes when the person comes back to cmux: exactly one probe per activation
/// (``appBecameActive()``, from the App's one `didBecomeActive` loop), no timer. A running process may not see
/// a grant made after it started, so a probe after a worker reported the grant off starts a fresh worker.
///
/// The App's one lives in its ``BrowserSharedStores``. This file: the helper, the worker and its answers.
/// CEFPageCapture+Requests.swift: the page's request, the bar, the probe.
@MainActor package final class CEFPageCapture {
    /// Finds the helper when a page first shares its screen; nil keeps every share in cmux.
    private let lookup: BrowserCaptureHelper.Lookup?
    /// The lookup's one run.
    private var found: Task<BrowserCaptureHelper?, Never>?
    /// The helper pages' screen shares run in, once found.
    private(set) var helper: BrowserCaptureHelper?
    /// Line sinks handed to the shim so far, one per `prepare`; the last one the shim took is ``currentSink``.
    private var sinks = 0
    /// The sink of the shim's current worker: lines of a sink a later `prepare` replaced are dropped
    /// (``workerSaid(_:sink:)``), as the shim drops them for its own generation.
    private var currentSink = 0
    let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "page-capture")

    /// - Parameter helper: The App's lookup of its Screen Sharing helper (`MacScreenHelper.pageCaptureHelper`);
    ///   nil, as in memory-only stores, keeps pages' screen shares in cmux's process.
    package init(helper lookup: BrowserCaptureHelper.Lookup?) {
        self.lookup = lookup
    }

    /// The loaded shim's page capture functions.
    var shim: CEFShimCapture? { CEFRuntime.shared.shim?.capture }

    /// Whether a page's screen share may go to the helper: the App gave a lookup and the loaded engine takes
    /// captures from the host. Whether the build carries a helper is known after ``foundHelper()``.
    var isSupported: Bool {
        lookup != nil && (shim?.isSupported ?? false)
    }

    /// This build's helper, looked up once (off the main actor), then kept.
    func foundHelper() async -> BrowserCaptureHelper? {
        if let helper { return helper }
        guard let found = lookUpHelper() else { return nil }
        helper = await found.value
        return helper
    }

    /// Starts the one lookup of the helper now, when it has not begun (``prepareLocation(engine:)`` waits for it before
    /// Chromium starts); nil with no lookup.
    @discardableResult
    func lookUpHelper() -> Task<BrowserCaptureHelper?, Never>? {
        guard let lookup else { return nil }
        if let found { return found }
        // task-owner: the one lookup of the helper's bundle; it ends on its own and later callers await its value
        let found = Task { await lookup() }
        self.found = found
        return found
    }

    /// Whether pages' location comes from the helper's worker (``prepareLocation(engine:)``), for this app run.
    private(set) var servesLocation = false
    /// Pages cmux allowed their location while the worker had not yet said whether the helper can read it
    /// (CEFPageCapture+Location.swift).
    var locationAllowances: [PageLocationAllowance] = []

    /// Before Chromium starts (`CEFRuntime.start`, once the library loaded): pages' location comes from the helper's
    /// worker, under the helper's own Location Services grant (§7.2), when `engine` (the loaded shim) takes captures
    /// from the helper and this build's helper reads location (``BrowserCaptureHelper/readsLocation``). Otherwise Chromium's own location source runs in cmux, as before, and
    /// the start does not look the helper up at all. Only ever turns it on: a second start's call once Chromium runs
    /// gets 0 from the shim and leaves the answer the first one got.
    func prepareLocation(engine: CEFShimCapture?) async {
        guard let engine, engine.isSupported, let use = engine.useHelperLocation, await foundHelper()?.readsLocation == true,
              use() == 1 else { return }
        servesLocation = true
        logger.notice("pages' location comes from the Screen Sharing helper")
    }

    private enum Worker {
        case none
        /// Started, waiting for its `ready` line.
        case starting([CheckedContinuation<Bool, Never>])
        case ready
    }

    /// What the worker said to `sources`.
    enum SourcesAnswer {
        case listed([BrowserCaptureSource])
        /// The helper may not record the screen.
        case needsGrant
        case failed
    }

    private var worker = Worker.none
    /// Bumped whenever a worker starts or ends: a start that awaited the spawn goes on only if it is still current.
    private var workerGeneration = 0
    /// The running worker said the helper may not record the screen: a grant made since reaches only a new process.
    private(set) var workerSawGrantOff = false
    /// `permissions` asks, answered in order.
    private var grantWaiters: [CheckedContinuation<Bool?, Never>] = []
    private var sourceWaiters: [Int32: CheckedContinuation<SourcesAnswer, Never>] = [:]
    private var nextSourcesID: Int32 = 1

    // CEFPageCapture+Requests.swift
    /// Pages' screen-share requests cmux is asking about, by Chromium's prompt token.
    var requests: [Int32: ScreenShareRequest] = [:]
    var probing = false
    /// An activation came while a probe ran: one more probe when it ends.
    var probeAgain = false
    /// Probes of the helper's grant so far (one per activation while a request waits), for the log.
    var probes = 0

    /// A worker that answers: the running one, or a new one started now. False when none could start.
    func startWorker() async -> Bool {
        switch worker {
        case .ready: return true
        case .starting: return await waitForReady()
        case .none: break
        }
        guard let helper, let prepare = shim?.prepare, let attach = shim?.attach else { return false }
        worker = .starting([])
        workerGeneration += 1
        let generation = workerGeneration
        // The shim replaces (and ends) the last worker's channel here; its lines come to a new sink, so a line of the
        // old one still on its way to the main actor is dropped.
        sinks += 1
        let sink = CEFPageCaptureLines(capture: self, sink: sinks).retained()
        let channel = prepare(sink.callback, sink.context)
        guard channel >= 0 else {
            sink.release()
            return workerEnded()
        }
        currentSink = sinks
        let pid = await helper.start(channel)
        // Dropped while it started: a later start owns the shim's channel now (this process sees it closed and exits).
        guard generation == workerGeneration else { return false }
        guard let pid, attach(pid) == 1 else { return workerEnded() }
        return await waitForReady()
    }

    private func waitForReady() async -> Bool {
        await withCheckedContinuation { continuation in
            if case .starting(let waiters) = worker {
                worker = .starting(waiters + [continuation])
            } else {
                continuation.resume(returning: false)
            }
        }
    }

    /// Ends this app's use of the worker: its waiters get no answer, and the next ``startWorker()`` starts a new one
    /// (whose channel replaces this one's in the shim, which ends the old process).
    func dropWorker() {
        _ = workerEnded()
    }

    private func workerEnded() -> Bool {
        let previous = worker
        worker = .none
        workerGeneration += 1
        workerSawGrantOff = false
        // Pages' location sessions ended with it (the shim tells Chromium); a page asks again for a new one.
        locationAllowances.removeAll()
        if case .starting(let waiters) = previous { waiters.forEach { $0.resume(returning: false) } }
        let grants = grantWaiters
        grantWaiters.removeAll()
        grants.forEach { $0.resume(returning: nil) }
        let sources = sourceWaiters
        sourceWaiters.removeAll()
        sources.values.forEach { $0.resume(returning: .failed) }
        return false
    }

    /// The helper's Screen Recording grant, read by the running worker; with `request`, macOS's prompt for the
    /// helper first (shown only the first time macOS ever asks). Nil when the worker did not answer.
    func screenRecordingGranted(request: Bool = false) async -> Bool? {
        guard case .ready = worker, let ask = shim?.ask, ask(request ? 2 : 1, 0) == 1 else { return nil }
        return await withCheckedContinuation { grantWaiters.append($0) }
    }

    /// The displays and windows the helper can capture now.
    func sources() async -> SourcesAnswer {
        guard case .ready = worker, let ask = shim?.ask else { return .failed }
        let id = nextSourcesID
        nextSourcesID = nextSourcesID == Int32.max ? 1 : nextSourcesID + 1
        guard ask(3, id) == 1 else { return .failed }
        return await withCheckedContinuation { sourceWaiters[id] = $0 }
    }

    /// One line of the worker, read off the main actor, or ``CEFPageCaptureWorkerLine/gone`` once its channel
    /// closed (``CEFPageCaptureLines``). `sink` is the `prepare` the line came through: one a later `prepare` replaced
    /// is dropped.
    func workerSaid(_ line: CEFPageCaptureWorkerLine, sink: Int) {
        guard sink == currentSink else { return }
        switch line {
        case .ready:
            guard case .starting(let waiters) = worker else { return }
            worker = .ready
            waiters.forEach { $0.resume(returning: true) }
        case .gone:
            // Held requests stay held: the next probe starts a new worker.
            _ = workerEnded()
        case .permissions(let granted):
            guard let granted else { return }
            workerSawGrantOff = !granted
            if !grantWaiters.isEmpty { grantWaiters.removeFirst().resume(returning: granted) }
        case .sources(let id, let sources):
            guard let id, let waiter = sourceWaiters.removeValue(forKey: id) else { return }
            waiter.resume(returning: .listed(sources))
        case .error(let code, let of, let id, let namesRequest):
            // Only an error that answers a `sources` (`of`): a capture's start with the same number answers its own.
            if of == "sources", let id, let waiter = sourceWaiters.removeValue(forKey: id) {
                if code == "needs_grant" { workerSawGrantOff = true }
                waiter.resume(returning: code == "needs_grant" ? .needsGrant : .failed)
            } else if !namesRequest, code == "capture_failed", !grantWaiters.isEmpty {
                // The grant could not be read.
                grantWaiters.removeFirst().resume(returning: nil)
            }
        case .location(let status, let services):
            // The helper's Location Services status, on a session's open and on every change (the shim tells Chromium).
            locationStatus(status: status, services: services)
        case .locationRefused(let namesRequest, let browser):
            // Only a refused session open carries the line's id (and its tab); a watch with no session is the page's
            // own denial.
            if namesRequest { locationRefused(browser: browser) }
        case .other:
            // started, stopped, ended, position, location_error: the shim ends Chromium's devices and hands it fixes itself.
            break
        }
    }
}
