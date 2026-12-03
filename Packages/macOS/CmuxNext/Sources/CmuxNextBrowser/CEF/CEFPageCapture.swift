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
    /// Where the shim's worker lines come in.
    private let lines = CEFPageCaptureLines()
    let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "page-capture")

    /// - Parameter helper: The App's lookup of its Screen Sharing helper (`MacScreenHelper.pageCaptureHelper`);
    ///   nil, as in memory-only stores, keeps pages' screen shares in cmux's process.
    package init(helper lookup: BrowserCaptureHelper.Lookup?) {
        self.lookup = lookup
        lines.capture = self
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
        // The shim replaces (and ends) the last worker's channel here; its lines come to `lines`.
        let sink = lines.retained()
        let channel = prepare(sink.callback, sink.context)
        guard channel >= 0 else {
            sink.release()
            return workerEnded()
        }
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

    /// One line of the worker, or `{"gone":{}}` once its channel closed (``CEFPageCaptureLines``).
    func workerSaid(_ json: String) {
        guard let said = CEFPageCaptureWorkerLine(json: json) else { return }
        switch said {
        case .ready:
            guard case .starting(let waiters) = worker else { return }
            worker = .ready
            waiters.forEach { $0.resume(returning: true) }
        case .gone:
            // Held requests stay held: the next probe starts a new worker.
            _ = workerEnded()
        case .permissions(let granted):
            workerSawGrantOff = !granted
            if !grantWaiters.isEmpty { grantWaiters.removeFirst().resume(returning: granted) }
        case .sources(let id, let listed):
            guard let waiter = sourceWaiters.removeValue(forKey: id) else { return }
            waiter.resume(returning: .listed(listed))
        case .error(let code, let id, let unaddressed):
            if let id, let waiter = sourceWaiters.removeValue(forKey: id) {
                if code == "needs_grant" { workerSawGrantOff = true }
                waiter.resume(returning: code == "needs_grant" ? .needsGrant : .failed)
            } else if unaddressed, code == "capture_failed", !grantWaiters.isEmpty {
                // The grant could not be read.
                grantWaiters.removeFirst().resume(returning: nil)
            }
        case .location(let status, let services):
            // The helper's Location Services status, on a session's open and on every change (the shim tells Chromium).
            locationStatus(status: status, services: services)
        case .locationRefused(let browser):
            locationRefused(browser: browser)
        case .other:
            // started, stopped, ended, position, location_error: the shim ends Chromium's devices and hands it fixes itself.
            break
        }
    }
}

/// One line of the page capture worker, read from its JSON by this nonisolated value type rather than in
/// ``CEFPageCapture``'s main-actor code: a `sources` answer lists every display and window the helper can share.
nonisolated enum CEFPageCaptureWorkerLine: Sendable {
    case ready
    case gone
    case permissions(screenRecording: Bool)
    /// The answer to the `sources` request `id`.
    case sources(id: Int32, [BrowserCaptureSource])
    /// An error. `id` names the `sources` request it answers, only when the line says so (`of`): a capture's start
    /// with the same number answers its own. `unaddressed` when the line names no request at all (a grant that could
    /// not be read).
    case error(code: String?, id: Int32?, unaddressed: Bool)
    /// The helper's Location Services status.
    case location(status: Int, services: Bool)
    /// A refused location session open, for the tab `browser`. A refused watch with no session (no `id`) is the
    /// page's own denial and reads as ``other``.
    case locationRefused(browser: Int32?)
    /// started, stopped, ended, position, location_error.
    case other

    /// The line `json` holds: one key naming what the worker said, with an object body; nil for anything else.
    init?(json: String) {
        guard let line = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any], line.count == 1,
              let first = line.first, let body = first.value as? [String: Any] else { return nil }
        switch first.key {
        case "ready": self = .ready
        case "gone": self = .gone
        case "permissions":
            guard let granted = body["screen_recording"] as? Bool else { return nil }
            self = .permissions(screenRecording: granted)
        case "sources":
            guard let id = (body["id"] as? NSNumber)?.int32Value else { return nil }
            self = .sources(id: id, Self.sources(body))
        case "error":
            let sourcesID = body["of"] as? String == "sources" ? (body["id"] as? NSNumber)?.int32Value : nil
            self = .error(code: body["code"] as? String, id: sourcesID, unaddressed: body["id"] == nil)
        case "location":
            self = .location(status: (body["status"] as? NSNumber)?.intValue ?? 0, services: body["services"] as? Bool ?? true)
        case "location_refused":
            self = body["id"] != nil ? .locationRefused(browser: (body["browser"] as? NSNumber)?.int32Value) : .other
        default: self = .other
        }
    }

    /// The displays (main first) and windows of a `sources` answer.
    static func sources(_ body: [String: Any]) -> [BrowserCaptureSource] {
        func number(_ item: [String: Any], _ key: String) -> Int { (item[key] as? NSNumber)?.intValue ?? 0 }
        let displays = (body["displays"] as? [[String: Any]] ?? []).compactMap { item -> BrowserCaptureSource? in
            guard let id = item["id"] as? String else { return nil }
            return BrowserCaptureSource(id: id, kind: .display, title: "", width: number(item, "width"), height: number(item, "height"),
                                        isMain: item["main"] as? Bool ?? false)
        }
        let windows = (body["windows"] as? [[String: Any]] ?? []).compactMap { item -> BrowserCaptureSource? in
            guard let id = item["id"] as? String, let title = item["title"] as? String, !title.isEmpty else { return nil }
            return BrowserCaptureSource(id: id, kind: .window, title: title, width: number(item, "width"), height: number(item, "height"))
        }
        return displays.filter(\.isMain) + displays.filter { !$0.isMain } + windows
    }
}
